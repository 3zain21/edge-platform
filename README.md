# Edge platform: branches send events, the cluster stores and watches them

A kubeadm Kubernetes cluster on 3 VirtualBox VMs. The control plane is the "head office" and runs the whole
platform. The two workers are the branches: each runs one producer that sends a JSON event every 10 seconds.
The events go through Kafka into PostgreSQL. Images are built by Jenkins, stored in a private Harbor registry,
and deployed from Git by Argo CD. Grafana shows node health and events per branch per minute, and an alert
fires when a branch stops sending.

Everything runs in the cluster and is built by one script. Only free and open-source tools are used.
No secrets are in Git: passwords are generated into `.env` (git-ignored) and into Kubernetes Secrets.

![Architecture](docs/architecture.png)

## Contents

1. [Rebuild from scratch](#1-rebuild-from-scratch)
2. [Layout](#2-layout)
3. [Tool choices and why](#3-tool-choices-and-why)
4. [How a change reaches the cluster](#4-how-a-change-reaches-the-cluster)
5. [Proof that it works](#5-proof-that-it-works)
6. [Known problems](#6-known-problems)

## 1. Rebuild from scratch

**The host needs** (details in [REQUIREMENTS.md](REQUIREMENTS.md)): 12 GB RAM, 4 CPU threads, 30 GB free disk, VT-x / AMD-V
switched on in the BIOS, and Ubuntu or Debian. These limits are not checked by the scripts.
`install.sh` installs the missing tools itself (VirtualBox, Vagrant, Ansible, git, curl, openssl, python3) with apt; it may ask for your sudo password.

    git clone <this repository> edge-platform && cd edge-platform
    ./install.sh                       # host-only network, 192.168.56.x (default)
    NET_MODE=bridged ./install.sh      # your LAN instead, 192.168.1.x

It takes 25 to 45 minutes, mostly image downloads. It is safe to run again if a step fails.
`./uninstall.sh` deletes the VMs, the SSH key and `.env`.

**If you change files and reinstall, commit them first** (`git add -A && git commit`). `install.sh` pushes the
committed state to Gitea, so uncommitted edits would not reach Jenkins and Argo CD.

What `install.sh` does, in order:

| Step | What happens |
|---|---|
| 1-2 | Installs missing host tools. Creates `.ssh/` and `.env` with random passwords (existing ones are kept). |
| 3-4 | `vagrant up`: controlplane (6 GB, 2 CPU), node01 and node02 (1 GB, 1 CPU each). Waits for SSH. |
| 5 | Ansible builds Kubernetes (containerd, kubeadm, Flannel), then installs storage, Harbor, Gitea, Jenkins and Argo CD with Helm. |
| 6 | `scripts/setup-gitea.sh` creates the repository in Gitea, pushes this project, makes a read-only token for Argo CD. |
| 7 | Ansible gives Argo CD that token and the application secrets, and creates the `root` application. |
| 8 | `scripts/trigger-build.sh` starts the first Jenkins build (producer and consumer images into Harbor). |
| 9 | Waits until Argo CD reports every application Synced and Healthy. |

Addresses (`<CP>` is `192.168.56.30`, or `192.168.1.30` in bridged mode). Passwords are in `.env`.

| Service | Address | User |
|---|---|---|
| Grafana | `http://<CP>:30300` | admin |
| Prometheus | `http://<CP>:30900` | |
| Alertmanager | `http://<CP>:30093` | |
| Jenkins | `http://<CP>:30090` | `JENKINS_ADMIN_USER` |
| Gitea | `http://<CP>:30080` | `GITEA_ADMIN_USER` |
| Harbor | `http://<CP>:30002` | admin |
| Argo CD | `https://<CP>:30443` | admin |

Argo CD password:

    vagrant ssh controlplane -c "kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d"

## 2. Layout

| Path | Purpose |
|---|---|
| `install.sh`, `uninstall.sh` | Build everything / remove everything |
| `REQUIREMENTS.md` | What the host needs (hardware, system, tools) |
| `vagrant/` | The 3 VMs |
| `ansible/` | Inventory, variables, playbooks and roles: Kubernetes first, then the platform tools |
| `platform/` | Helm values and manifests for Harbor, Gitea and Jenkins (templates, no secrets) |
| `apps/` | Producer and consumer code with Dockerfiles |
| `Jenkinsfile` | The pipeline: build both images, push to Harbor, write the new tag to Git |
| `gitops/apps/` | Argo CD Applications (`edge`, `monitoring`). The `root` application watches this folder. |
| `gitops/edge/` | Kafka, PostgreSQL, consumer and producers |
| `gitops/monitoring/` | Prometheus, Alertmanager, Grafana (dashboard and data source as files), node-exporter |
| `scripts/` | `setup-gitea.sh` (repo, push, token), `trigger-build.sh` (first build) |
| `docs/` | Architecture diagram and screenshots |

## 3. Tool choices and why

| Need | Choice | Why |
|---|---|---|
| Cluster | kubeadm on 3 Vagrant VMs, containerd, Flannel | Required by the task. Flannel is the simplest CNI; it picks its interface by IP, so it works on other machines. Its version is pinned, and its images are pulled in advance on every node, so a stalled download cannot freeze the install. |
| Placement | Whole platform on the control plane; workers run only producers | Matches the story (head office and branches) and the memory: the workers need only 1 GB. Everything that needs a volume sits next to its data. |
| Provisioning | Vagrant + Ansible | Vagrant makes the VMs; Ansible is repeatable and idempotent. Both are readable text in Git. |
| Registry | Harbor on the control plane | A real registry with projects and users. Plain HTTP and Trivy off to save memory (see known problems). |
| Source control | Gitea inside the cluster | The whole flow stays on-prem and rebuilds with the cluster. Own PostgreSQL. |
| CI | Jenkins (Helm, JCasC) with Kaniko | The job is created from code. Kaniko builds images in a pod without a Docker daemon, one container per image. |
| CD | Argo CD, app-of-apps | The cluster state comes from Git. Jenkins never has cluster access. `selfHeal` undoes manual changes. Unused parts (SSO, notifications, ApplicationSets) are switched off to save memory. |
| Queue | Apache Kafka, single node (KRaft) | The task asks for a queue; Kafka keeps events if the consumer is down. Client library: `confluent-kafka` (librdkafka), for manual offset commits. |
| Database | PostgreSQL on a PersistentVolume | Events survive a pod restart because the data is on a volume, not in the container. |
| Storage | local-path-provisioner | kubeadm has no storage provisioner. Volumes are folders on the node's disk. |
| Metrics | Prometheus + node-exporter, Alertmanager | Standard pairing. The consumer counts stored events per branch (`branch_events_total{branch}`). |
| Dashboard | Grafana, provisioned from files | Data source and dashboard are in Git, so a rebuild gives the same dashboard. |
| Install method | Ansible runs Helm for the platform tools; Argo CD deploys the apps and monitoring | Platform tools are installed once and need secrets; the apps change often and belong in Git. |

## 4. How a change reaches the cluster

1. A developer pushes to Gitea (or edits a file in its web page).
2. Jenkins polls Gitea every minute, sees the commit, builds `producer` and `consumer` with Kaniko and pushes
   `<CP>:30002/library/<app>:<commit-id>` to Harbor. The tag is the commit id, never `latest`.
3. Jenkins edits the tag in `gitops/edge/kustomization.yaml` and commits it with `[skip ci]`, so it does not
   build its own commit again.
4. Argo CD sees that commit (it checks Git every 3 minutes) and rolls the new image out. Nobody runs
   `kubectl apply`.

Argo CD has read-only access to Git. The edge database password, the Grafana password and the Harbor login
exist only as Kubernetes Secrets created by Ansible from `.env`.

## 5. Proof that it works

Put the screenshots in `docs/screenshots/` after you run these checks. Commands are run from the project folder.

**1. Cluster:** 3 nodes Ready, all pods Running. Only the producers and the system pods (Flannel, kube-proxy,
node-exporter) run on the workers.

    vagrant ssh controlplane -c "kubectl get nodes -o wide"
    vagrant ssh controlplane -c "kubectl get pods -A -o wide"
    vagrant ssh controlplane -c "kubectl get pods -A -o wide | grep -E 'node01|node02'"

**2. Argo CD applications:** `root`, `edge` and `monitoring` are Synced and Healthy.

    vagrant ssh controlplane -c "kubectl -n argocd get app"

**3. Images come from Harbor with a version tag:** the pods use `<CP>:30002/library/...:<commit-id>`.

    vagrant ssh controlplane -c "kubectl -n edge get pods -o jsonpath='{range .items[*]}{.metadata.name}{\"  \"}{.spec.containers[0].image}{\"\n\"}{end}'"

Also screenshot the `library` project in Harbor and the green Jenkins build.

**4. Events arrive and are stored:**

    vagrant ssh controlplane -c "kubectl -n edge logs deploy/consumer --tail=5"
    vagrant ssh controlplane -c "kubectl -n edge exec deploy/postgres -- psql -U events -d events -c \"select branch, count(*), max(received_at) from branch_events group by branch\""

**5. Events survive a database restart:** note the counts, delete the pod, wait until it is Running, query again.
The counts must be the same or higher, never lower.

    vagrant ssh controlplane -c "kubectl -n edge delete pod -l app=postgres"
    vagrant ssh controlplane -c "kubectl -n edge get pods -l app=postgres -w"

**6. Dashboard:** open Grafana, dashboard "Edge platform": nodes reporting, branches sending, events per
branch per minute, CPU, memory and disk per node.

**7. A code change is deployed from Git.** Edit `apps/producer/producer.py` in Gitea (or push from your machine):
change the startup line to `print(f"{BRANCH}: producer v2, sending to ...")` and commit it without `[skip ci]`.
Then:
- Jenkins starts a new build within a minute and finishes in 3 to 6 minutes.
- Gitea shows a new commit `ci: deploy <id> [skip ci]` from Jenkins (and no further ones, so there is no loop).
- Within 3 minutes Argo CD rolls the pods to the new tag. To skip the wait:
  `kubectl -n argocd annotate app edge argocd.argoproj.io/refresh=hard --overwrite`
- `kubectl -n edge logs deploy/producer-1 | head -1` shows `producer v2`, and the event counts keep growing.

To roll back, revert the commit (`git revert`); the same pipeline puts the old version back.

**8. The alert fires.** Argo CD would undo a manual `kubectl scale`, so stop the branch through Git (the
`[skip ci]` keeps Jenkins from building):

    git pull --rebase gitea main
    sed -i '/name: producer-2/,/replicas:/ s/replicas: 1/replicas: 0/' gitops/edge/producers.yaml
    git commit -am "test: stop producer-2 [skip ci]" && git push gitea main

After 5 to 7 minutes (Argo CD poll, 2-minute rate window, 1 minute `for`), `BranchStoppedSending` for
`branch-2` is firing in Prometheus (`/alerts`), Alertmanager and the Grafana panel "Firing alerts".
Then undo it and watch it resolve:

    git revert --no-edit HEAD && git push gitea main

(`git pull` and `git push` to Gitea need the credentials from `.env`; `scripts/setup-gitea.sh` shows how it passes them.)

**9. Rebuild test:** `./uninstall.sh --yes && ./install.sh`, then repeat checks 1 to 4.

## 6. Known problems

- **Plain HTTP everywhere.** Harbor, Gitea, Jenkins and Grafana have no TLS. Fine on a private lab network, not for
  production. containerd is told to trust Harbor over HTTP (`registry_trust` role and `config_path`).
- **Jenkins pushes to Harbor as `admin`.** A robot account limited to the `library` project would be safer.
- **Kafka has no authentication or encryption** and runs as one node, so there is no replication.
- **One node does everything.** The control plane (6 GB, 2 CPUs) hosts Kubernetes itself and all the tools. If it
  runs out of memory or CPU, the API server suffers too, and there is no high availability. During a build, Kaniko
  adds up to 768 MB. Check with `free -m`.
- **Slow starts on a small host.** After the install or a host reboot, Harbor, Jenkins and Argo CD can take 10 to
  15 minutes to settle, and restart a few times while they wait for their databases. Wait before debugging.
- **A stalled image download can leave a node NotReady.** This happened once with Flannel on a slow connection.
  The `prepull` role now pulls the Flannel images with a time limit and retries before the nodes are checked.
  Other images are still pulled by Kubernetes on demand.
- **Flannel is pinned** (`flannel_version` in `ansible/group_vars/all.yml`). An upgrade means changing that version
  and checking that `flannel_images` still match the new manifest.
- **One Kaniko container per image.** Kaniko must run once per container; a second build in the same container
  reuses files of the first and leaves them out of the image (the consumer image lacked `confluent_kafka` because of this).
- **Kaniko is archived upstream** (the image still works, but gets no updates). `alpine/git:latest` in the
  `Jenkinsfile` is not pinned. The Gitea and Jenkins chart versions are not pinned yet (`ansible/group_vars/all.yml`).
- **The first Jenkins build is started by `install.sh`.** Jenkins creates its job before the repository exists in
  Gitea, so its own automatic first build fails with "Repository not found". It can be ignored.
- **Uncommitted changes are not deployed.** `install.sh` pushes the committed state; commit before reinstalling.
- **Alert limits.** `BranchStoppedSending` needs the consumer to be running; if the consumer is down,
  `EventPipelineDown` fires instead. Alertmanager has no receiver (no mail or chat), so alerts are visible
  in its UI and in Grafana only.
- **Monitoring data is short-lived.** Prometheus keeps 3 days on a 2 GB volume. Grafana and Alertmanager keep nothing:
  everything they need comes from Git.
- **Bridged mode** needs a free `192.168.1.30-32` range on the LAN. Host-only (default) has no such requirement.
