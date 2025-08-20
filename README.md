# Kubernetes on LXC for Development

LXC (with LXD) gives you VM-like environments that start in seconds, use a fraction of the RAM/CPU, and are easier to clone/snapshot—perfect for fast, repeatable dev/test loops. VMs are still better when you need a different kernel/OS type (e.g., Windows) or strong isolation.

Why LXC for dev/test

- Speed & density.
  Containers share the host kernel → near-instant boot, low overhead. You can run many more test environments per host than with VMs.

- VM-like usability.
  LXC “system containers” run a full distro with systemd, ssh, cron, etc.—it feels like a small VM but lighter.

- Snapshots & cloning.
  LXD makes copy-on-write snapshots/clones trivial → branch-based test environments or quick rollbacks.

- Reproducibility.
  Image server + profiles = consistent OS + packages + limits across teammates and CI.

- Networking made easy.
  Built-in bridges, macvlan, or OVN (virtual routers/switches) let you model multi-subnet labs without heavyweight virtual networking.

- Storage flexibility.
  ZFS/Btrfs/LVM thin-provisioning → fast copies and minimal disk growth until you actually write data.

## Install LXC on Ubuntu

- Install packages

  ```bash
  sudo apt update
  sudo apt install -y lxc
  ```

- Install & add your user to the lxd group

  ```bash
  sudo snap install lxd
  sudo usermod -aG lxd $USER
  newgrp lxd
  ```

- Then initialize:

```bash
sudo lxd init
# accept defaults, or pick a storage pool (zfs/btrfs/dir) and a bridge
```

## Run

```bash
make up

make run

make destroy
```
