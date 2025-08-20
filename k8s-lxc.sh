#!/usr/bin/env bash
set -euo pipefail

MASTER="cp1"
WORKERS=("w1" "w2" "w3")
PROFILE="k8s"
IMAGE="ubuntu:24.04"
POD_CIDR="10.244.0.0/16"

help() {
	echo "Usage: $0 {up|verify|demo|destroy}"
}

install_lxd() {
	if ! command -v lxc >/dev/null 2>&1; then
		echo ">>> Installing LXD"
		sudo snap install lxd
	fi
	sudo usermod -aG lxd "$USER" || true
}

init_lxd() {
	if ! lxc remote list -f json | jq -e '.[] | select(.Addr=="https://cloud-images.ubuntu.com/releases/")' >/dev/null; then
		lxc remote add ubuntu https://cloud-images.ubuntu.com/releases \
			--protocol=simplestreams --public
	fi
	if ! lxc network list | grep -q lxdbr0; then
		cat <<'YAML' | sudo lxd init --preseed
config: {}
networks:
- name: lxdbr0
  type: bridge
  config:
    ipv4.address: auto
    ipv4.nat: "true"
    ipv6.address: "none"
storage_pools:
- name: default
  driver: zfs
  config:
    size: 30GB
profiles:
- name: default
  config: {}
  devices:
    root:
      path: /
      pool: default
      type: disk
cluster: null
YAML
	fi
}

create_profile() {
	lxc profile create "$PROFILE" 2>/dev/null || true
	cat <<EOF | lxc profile edit "$PROFILE"
config:
  limits.cpu: "2"
  limits.memory: 4GiB
  linux.kernel_modules: overlay, nf_nat, br_netfilter
  raw.lxc: |
    lxc.apparmor.profile = unconfined
    lxc.cap.drop =
    lxc.mount.auto = proc:rw sys:rw cgroup:rw
  security.nesting: "true"
  security.privileged: "true"
description: "Profile for Kubernetes-in-LXC (dev)"
devices:
  kmsg:
    type: unix-char
    path: /dev/kmsg
name: $PROFILE
EOF
}

launch_nodes() {
	if ! lxc info "$MASTER" >/dev/null 2>&1; then
		lxc launch "$IMAGE" "$MASTER" -p default -p "$PROFILE"
	fi
	for w in "${WORKERS[@]}"; do
		if ! lxc info "$w" >/dev/null 2>&1; then
			lxc launch "$IMAGE" "$w" -p default -p "$PROFILE"
		fi
	done
	sleep 10
	lxc list
}

setup_nodes() {
	echo ">>> Setup nodes"

	SCRIPT=$(
		cat <<'EOS'
set -euxo pipefail
echo ">>> Updating apt"
apt-get update -y

echo ">>> Installing dependencies"
apt-get install -y apt-transport-https ca-certificates curl gnupg

echo ">>> Disabling swap"
sed -ri "s/^([^#].*swap.*)/# \1/" /etc/fstab || true
swapoff -a || true

echo ">>> Installing containerd"
apt-get install -y containerd

echo ">>> Installing crictl (comes with containerd in Ubuntu, verify config later)"
crictl --version || true

echo ">>> Setting sysctls"
cat >/etc/sysctl.d/99-k8s-net.conf <<EOF2
net.ipv4.ip_forward=1
net.bridge.bridge-nf-call-iptables=1
net.bridge.bridge-nf-call-ip6tables=1
EOF2
sysctl --system

echo ">>> Adding Kubernetes repo"
mkdir -p /etc/apt/keyrings
rm -f /etc/apt/keyrings/kubernetes-apt-keyring.gpg
curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.30/deb/Release.key | \
  gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v1.30/deb/ /" > /etc/apt/sources.list.d/kubernetes.list

echo ">>> Installing kubelet/kubeadm/kubectl"
apt-get update -y
apt-get install -y kubelet kubeadm kubectl
apt-mark hold kubelet kubeadm kubectl
systemctl enable --now kubelet || true   # kubelet will flap until kubeadm init/join

echo ">>> Node package setup complete"
EOS
	)

	echo ">>> Setting up $MASTER"
	lxc exec "$MASTER" -- bash -lc "$SCRIPT"

	for w in "${WORKERS[@]}"; do
		echo ">>> Setting up $w"
		lxc exec "$w" -- bash -lc "$SCRIPT"
	done
}

fix_containerd_all() {
	echo ">>> Writing minimal containerd config + crictl endpoints on all nodes"
	for n in "$MASTER" "${WORKERS[@]}"; do
		echo ">>> [$n] configuring containerd"
		lxc exec "$n" -- bash -lc '
      set -eux
      mkdir -p /etc/containerd
      cat >/etc/containerd/config.toml <<EOF
version = 2

[plugins]
  [plugins."io.containerd.grpc.v1.cri"]
    sandbox_image = "registry.k8s.io/pause:3.9"
    [plugins."io.containerd.grpc.v1.cri".containerd]
      snapshotter = "overlayfs"
      [plugins."io.containerd.grpc.v1.cri".containerd.runtimes]
        [plugins."io.containerd.grpc.v1.cri".containerd.runtimes.runc]
          runtime_type = "io.containerd.runc.v2"
          [plugins."io.containerd.grpc.v1.cri".containerd.runtimes.runc.options]
            SystemdCgroup = true
EOF
      systemctl restart containerd
      crictl config runtime-endpoint unix:///run/containerd/containerd.sock
      crictl config image-endpoint   unix:///run/containerd/containerd.sock
      echo ">>> crictl info (important bits):"
      crictl info | egrep -i "systemdCgroup|sandboxImage|RuntimeReady|NetworkReady|containerdEndpoint" || true
    '
	done
}

init_controlplane() {
	echo ">>> [cp1] initializing control plane (pod CIDR: $POD_CIDR)"

	# Clean slate in case of partial attempts (safe to run multiple times)
	lxc exec "$MASTER" -- kubeadm reset -f || true
	lxc exec "$MASTER" -- bash -lc 'rm -rf /etc/cni/net.d/* || true'

	# Run kubeadm init (ignore SystemVerification preflight in LXC)
	if ! lxc exec "$MASTER" -- bash -lc \
		"set -euxo pipefail; kubeadm init --pod-network-cidr=$POD_CIDR --ignore-preflight-errors=SystemVerification"; then
		echo "!!! [cp1] kubeadm init failed; showing kubelet logs:"
		lxc exec "$MASTER" -- bash -lc 'journalctl -u kubelet -n 200 --no-pager || true'
		exit 1
	fi

	echo ">>> [cp1] configuring kubectl for root"
	lxc exec "$MASTER" -- bash -lc '
    set -eux
    mkdir -p $HOME/.kube
    cp -f /etc/kubernetes/admin.conf $HOME/.kube/config
    chown $(id -u):$(id -g) $HOME/.kube/config
  '

	echo ">>> [cp1] waiting for API server to respond (port 6443 + kubectl)"
	lxc exec "$MASTER" -- bash -lc '
    set -euo pipefail
    for i in {1..200}; do  # ~10 minutes
      if ss -ltn sport = :6443 >/dev/null 2>&1 && \
         kubectl version --short --request-timeout=3s >/dev/null 2>&1; then
        echo ">>> apiserver OK"; exit 0
      fi
      if (( i % 10 == 0 )); then
        echo ">>> still waiting (i=$i) recent kubelet events:"
        journalctl -u kubelet -n 20 --no-pager | sed -n "s/.*\(Pulling image.*\|Started container.*\|Failed to pull.*\)/\1/p" || true
      fi
      sleep 3
    done
    echo "!!! apiserver timeout"; exit 1
  '

	echo ">>> [cp1] applying Flannel CNI"
	lxc exec "$MASTER" -- bash -lc '
    set -eux
    kubectl apply -f https://raw.githubusercontent.com/flannel-io/flannel/refs/heads/master/Documentation/kube-flannel.yml
  '

	echo ">>> [cp1] waiting for flannel to be Ready"
	lxc exec "$MASTER" -- bash -lc '
    set -e
    for i in {1..90}; do
      notready=$(kubectl -n kube-flannel get pods --no-headers 2>/dev/null | awk "{print \$3}" | grep -vE "Running|Completed" || true)
      if [ -z "$notready" ]; then
        echo ">>> flannel OK"
        exit 0
      fi
      echo ">>> waiting flannel... ($i/90)"; sleep 2
    done
    echo "!!! flannel not ready in time"
    kubectl -n kube-flannel get pods -o wide || true
    exit 1
  '

	echo ">>> [cp1] control plane ready"
}

join_workers() {
	echo ">>> generating join command from cp1"

	# Build join command and append the LXC preflight ignore
	JOIN_CMD=$(lxc exec "$MASTER" -- bash -lc \
		"kubeadm token create --print-join-command 2>/dev/null || kubeadm token create --print-join-command")
	if [ -z "$JOIN_CMD" ]; then
		echo "!!! failed to get join command from cp1"
		exit 1
	fi
	JOIN_CMD="$JOIN_CMD --ignore-preflight-errors=SystemVerification"
	echo ">>> JOIN_CMD=$JOIN_CMD"

	# Prepare and join each worker
	for w in "${WORKERS[@]}"; do
		echo ">>> [$w] resetting any previous attempt and cleaning CNI"
		lxc exec "$w" -- kubeadm reset -f || true
		lxc exec "$w" -- bash -lc 'rm -rf /etc/cni/net.d/* || true'

		echo ">>> [$w] joining cluster"
		if ! lxc exec "$w" -- bash -lc "$JOIN_CMD"; then
			echo "!!! [$w] join failed; kubelet status:"
			lxc exec "$w" -- bash -lc 'systemctl status --no-pager --full kubelet | head -n 80 || true'
			exit 1
		fi
	done

	echo ">>> waiting for all nodes to be Ready"
	lxc exec "$MASTER" -- bash -lc '
    set -e
    for i in {1..60}; do
      notready=$(kubectl get nodes --no-headers | awk "{print \$2}" | grep -vE "^Ready$" || true)
      if [ -z "$notready" ]; then
        kubectl get nodes -o wide
        echo ">>> all nodes Ready"
        exit 0
      fi
      echo ">>> waiting nodes Ready... ($i/60)"; sleep 3
    done
    echo "!!! nodes not Ready in time"
    kubectl get nodes -o wide || true
    kubectl get pods -A -o wide || true
    exit 1
  '

	wait_for_flannel_all
}

wait_for_flannel_all() {
	echo ">>> waiting for flannel DaemonSet to be Ready on all nodes"
	lxc exec "$MASTER" -- bash -lc '
    set -euo pipefail
    # up to ~10 minutes, prints progress every ~15s
    for i in {1..40}; do
      ready=$(kubectl -n kube-flannel get ds kube-flannel-ds -o jsonpath="{.status.numberReady}" 2>/dev/null || echo 0)
      desired=$(kubectl -n kube-flannel get ds kube-flannel-ds -o jsonpath="{.status.desiredNumberScheduled}" 2>/dev/null || echo 0)
      echo ">>> flannel ready $ready/$desired"
      if [ "$desired" != "0" ] && [ "$ready" = "$desired" ]; then
        kubectl -n kube-flannel get pods -o wide
        exit 0
      fi
      kubectl -n kube-flannel get pods -o wide | sed -n "1,5p" || true
      sleep 15
    done
    echo "!!! flannel not fully ready"
    kubectl -n kube-flannel describe ds kube-flannel-ds || true
    exit 1
  '
}

prepull_images_all() {
	echo ">>> Pre-pulling kubeadm images on all nodes"
	for n in "$MASTER" "${WORKERS[@]}"; do
		lxc exec "$n" -- bash -lc '
      set -euo pipefail
      kv=$(kubeadm version -o short 2>/dev/null || echo v1.30.0)
      kubeadm config images pull --kubernetes-version "$kv" || true
    '
	done
}

verify_cluster() {
	echo ">>> verifying from cp1"
	lxc exec "$MASTER" -- bash -lc '
    set -eux
    kubectl get nodes -o wide
    echo "-----"
    kubectl get pods -A -o wide
    echo "-----"
    echo "[kube-flannel]"
    kubectl -n kube-flannel get ds -o wide || true
  '
}

demo_nginx() {
	lxc exec "$MASTER" -- bash -lc '
    kubectl create deployment nginx --image=nginx:stable || true
    kubectl expose deployment nginx --port=80 --type=NodePort || true
    kubectl get svc nginx -o wide
  '
}

destroy_all() {
	for n in "$MASTER" "${WORKERS[@]}"; do
		lxc delete -f "$n" 2>/dev/null || true
	done
	lxc profile delete "$PROFILE" 2>/dev/null || true
}

case "${1:-}" in
up)
	install_lxd
	echo ">>> LXD installed successfully."
	init_lxd
	echo ">>> LXD initialized successfully."
	create_profile
	echo ">>> Profile created successfully."
	launch_nodes
	echo ">>> Nodes launched successfully."
	setup_nodes
	echo ">>> Nodes package setup complete."
	fix_containerd_all
	echo ">>> containerd configured on all nodes."
	prepull_images_all
	echo ">>> Pre-pulling kubeadm images on all nodes."
	init_controlplane
	echo ">>> Control plane initialized successfully."
	join_workers
	echo ">>> Workers joined successfully."
	verify_cluster
	echo ">>> Cluster verification complete."
	;;
verify) verify_cluster ;;
demo) demo_nginx ;;
destroy) destroy_all ;;
*) help ;;
esac
