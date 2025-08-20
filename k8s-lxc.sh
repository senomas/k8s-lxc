#!/usr/bin/env bash
set -euo pipefail

MASTER="cp1"
WORKERS=("w1" "w2" "w3")
PROFILE="k8s"
IMAGE="ubuntu:24.04"
POD_CIDR="10.244.0.0/16"
FLANNEL_VERSION="v0.27.2" # pin for stability

help() {
	echo "Usage: $0 {up|verify|demo|destroy|kubeconfig}"
}

install_lxd() {
	if ! command -v lxc >/dev/null 2>&1; then
		echo ">>> Installing LXD"
		sudo snap install lxd
	fi
	sudo usermod -aG lxd "$USER" || true
}

init_lxd() {
	# Add ubuntu simplestreams remote if missing (avoid jq dependency)
	if ! lxc remote list 2>/dev/null | grep -q 'cloud-images.ubuntu.com/releases'; then
		lxc remote add ubuntu https://cloud-images.ubuntu.com/releases \
			--protocol=simplestreams --public
	fi

	# Create default network/storage if missing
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
  # Flannel vxlan backend needs vxlan; others are for k8s-in-LXC
  linux.kernel_modules: overlay, nf_nat, br_netfilter, vxlan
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
	lxc list || true
}

setup_nodes() {
	echo ">>> Setup nodes"

	SCRIPT=$(
		cat <<'EOS'
set -euxo pipefail
echo ">>> Updating apt"
apt-get update -y

echo ">>> Installing deps"
apt-get install -y apt-transport-https ca-certificates curl gnupg

echo ">>> Disable swap"
sed -ri "s/^([^#].*swap.*)/# \1/" /etc/fstab || true
swapoff -a || true

echo ">>> Install containerd"
apt-get install -y containerd

echo ">>> Sysctls for k8s + flannel"
cat >/etc/sysctl.d/99-k8s-net.conf <<'EOF2'
net.ipv4.ip_forward=1
net.bridge.bridge-nf-call-iptables=1
net.bridge.bridge-nf-call-ip6tables=1
# flannel/vxlan is happier with loose rp_filter
net.ipv4.conf.all.rp_filter=0
net.ipv4.conf.default.rp_filter=0
EOF2
sysctl --system

echo ">>> Ensure CNI dirs"
mkdir -p /etc/cni/net.d /opt/cni/bin /var/lib/cni

echo ">>> Kubernetes repo"
mkdir -p /etc/apt/keyrings
rm -f /etc/apt/keyrings/kubernetes-apt-keyring.gpg
curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.30/deb/Release.key | \
  gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v1.30/deb/ /" > /etc/apt/sources.list.d/kubernetes.list

echo ">>> Install kubelet/kubeadm/kubectl"
apt-get update -y
apt-get install -y kubelet kubeadm kubectl
apt-mark hold kubelet kubeadm kubectl
systemctl enable --now kubelet || true  # flaps until init/join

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
	echo ">>> containerd config + crictl endpoints on all nodes"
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
      crictl info | egrep -i "systemdCgroup|sandboxImage|RuntimeReady|NetworkReady|containerdEndpoint" || true
    '
	done
}

prepull_images_all() {
	echo ">>> Pre-pulling kubeadm images on all nodes"
	for n in "$MASTER" "${WORKERS[@]}"; do
		echo ">>> [$n] kubeadm config images pull"
		lxc exec "$n" -- bash -lc '
      set -euo pipefail
      kv=$(kubeadm version -o short 2>/dev/null || echo v1.30.0)
      kubeadm config images pull --kubernetes-version "$kv" || true
    '
	done
}

init_controlplane() {
	echo ">>> [cp1] initializing control plane (pod CIDR: $POD_CIDR)"
	lxc exec "$MASTER" -- kubeadm reset -f || true
	lxc exec "$MASTER" -- bash -lc 'rm -rf /etc/cni/net.d/* || true'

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

	echo ">>> [cp1] applying Flannel CNI ($FLANNEL_VERSION)"
	lxc exec "$MASTER" -- bash -lc "
    set -eux
    kubectl apply -f https://raw.githubusercontent.com/flannel-io/flannel/${FLANNEL_VERSION}/Documentation/kube-flannel.yml
  "

	echo ">>> [cp1] waiting for flannel to be Ready on cp1"
	lxc exec "$MASTER" -- bash -lc '
    set -e
    kubectl -n kube-flannel rollout status ds/kube-flannel-ds --timeout=10m
    kubectl -n kube-flannel get pods -o wide
  '

	echo ">>> [cp1] control plane ready"
}

wait_for_flannel_all() {
	echo ">>> waiting for flannel DaemonSet to be Ready on all nodes"
	lxc exec "$MASTER" -- bash -lc '
    set -euo pipefail
    for i in {1..40}; do
      ready=$(kubectl -n kube-flannel get ds kube-flannel-ds -o jsonpath="{.status.numberReady}" 2>/dev/null || echo 0)
      desired=$(kubectl -n kube-flannel get ds kube-flannel-ds -o jsonpath="{.status.desiredNumberScheduled}" 2>/dev/null || echo 0)
      echo ">>> flannel ready ${ready}/${desired}"
      if [ "$desired" != "0" ] && [ "$ready" = "$desired" ]; then
        kubectl -n kube-flannel get pods -o wide
        exit 0
      fi
      sleep 15
    done
    echo "!!! flannel not fully ready"
    kubectl -n kube-flannel describe ds kube-flannel-ds || true
    exit 1
  '
}

join_workers() {
	echo ">>> generating join command from cp1"
	JOIN_CMD=$(lxc exec "$MASTER" -- bash -lc \
		"kubeadm token create --print-join-command 2>/dev/null || kubeadm token create --print-join-command")
	if [ -z "$JOIN_CMD" ]; then
		echo "!!! failed to get join command from cp1"
		exit 1
	fi
	JOIN_CMD="$JOIN_CMD --ignore-preflight-errors=SystemVerification"
	echo ">>> JOIN_CMD=$JOIN_CMD"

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

	wait_for_flannel_all

	echo ">>> waiting for all nodes to be Ready"
	lxc exec "$MASTER" -- bash -lc '
    set -e
    for i in {1..100}; do
      notready=$(kubectl get nodes --no-headers | awk "{print \$2}" | grep -vE "^Ready$" || true)
      if [ -z "$notready" ]; then
        kubectl get nodes -o wide
        echo ">>> all nodes Ready"
        exit 0
      fi
      echo ">>> waiting nodes Ready... ($i/100)"; sleep 3
    done
    echo "!!! nodes not Ready in time"
    kubectl get nodes -o wide || true
    kubectl get pods -A -o wide || true
    exit 1
  '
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
    set -e
    kubectl create deployment nginx --image=nginx:stable || true
    kubectl expose deployment nginx --port=80 --type=NodePort || true
    kubectl get svc nginx -o wide
  '
}

pull_kubeconfig() {
	echo ">>> pulling admin kubeconfig to ~/.kube/cp1.conf"
	mkdir -p "$HOME/.kube"
	lxc file pull "${MASTER}/etc/kubernetes/admin.conf" "$HOME/.kube/cp1.conf"
	chmod 600 "$HOME/.kube/cp1.conf"
	echo "Use: KUBECONFIG=$HOME/.kube/cp1.conf kubectl get nodes"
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
	echo ">>> kubeadm images pre-pulled."
	init_controlplane
	echo ">>> Control plane initialized successfully."
	join_workers
	echo ">>> Workers joined successfully."
	verify_cluster
	echo ">>> Cluster verification complete."
	;;
verify) verify_cluster ;;
demo) demo_nginx ;;
kubeconfig) pull_kubeconfig ;;
destroy) destroy_all ;;
*) help ;;
esac
