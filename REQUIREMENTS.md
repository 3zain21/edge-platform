# Requirements

The platform runs on one host machine, as 3 VirtualBox VMs.

## Hardware (minimum)

| | Minimum | Why |
|---|---|---|
| RAM | 12 GB | The VMs use 8 GB (control plane 6 GB, two workers 1 GB each); Ubuntu and your desktop need the rest |
| CPU | 4 threads | The VMs use 4 (2 + 1 + 1) |
| Free disk | 30 GB | VM disks, the Ubuntu box, container images |
| CPU feature | VT-x / AMD-V on | Needed by VirtualBox; switch it on in the BIOS |

These are not checked by the scripts. If the host is too small, VMs start slowly or pods crash-loop.

## System

Ubuntu or Debian. `install.sh` installs the tools below with apt. On another system, install them yourself.

## Tools (installed by install.sh when missing)

| Tool | Used for | Source |
|---|---|---|
| VirtualBox | runs the VMs | Ubuntu repository |
| Vagrant | creates the VMs from `vagrant/Vagrantfile` | HashiCorp repository |
| Ansible | builds Kubernetes and the platform | Ubuntu repository |
| git, curl, openssl, python3 | scripts | Ubuntu repository |

The list is in `requirements.conf`. `sudo` is used, so you may be asked for your password.
If VirtualBox was just installed and its kernel module does not load, reboot once.
With Secure Boot on, the module must be signed, or Secure Boot disabled.
