# Reusing Old Laptops and Small Desktops as a Beowulf Cluster
 
Senior capstone project (CSCI-C486) by Robert Huyvaert. Advisor: Dr. Sridhar Ramachandran.
 
## Overview
This repository holds the shell scripts, YAML, and configuration files used to build and test a Beowulf cluster from old laptops and small-form-factor computers that would otherwise have been thrown away. One head node (`gameserver`) and five worker nodes (`node01` to `node05`) sit on an isolated network (192.168.10.0/24). The head node serves boot, install, package, storage and scheduling services to the workers. The workers have no route to the internet: they install everything from an offline package repository on the head.
 
The cluster is tested for raw performance (HPL), network behavior, scaling with each added node, Docker overhead, power use and efficiency, and a set of functional and non-functional requirement checks.
 
## Contents
- [Section 1: Software and hardware](#section-1-software-and-hardware)
- [Section 2: Build guides and repository layout](#section-2-build-guides-and-repository-layout)
- [Section 3: Running the tests](#section-3-running-the-tests)
- [Section 4: Results](#section-4-results)
 
## Section 1: Software and hardware
 
### Software list
| Program | Version | Purpose |
| --- | --- | --- |
| Ubuntu Server | 26.04 | Operating system on every node, installed unattended with autoinstall. The benchmark container image is also built on Ubuntu 26.04 |
| Open MPI | 5.0.11 | Message passing between nodes. Built once with PMIx and shared from `/apps/openmpi` |
| OpenBLAS | 0.3.34 | Linear algebra library used by HPL. Built with DYNAMIC_ARCH and shared from `/apps/openblas` |
| HPL (High-Performance Linpack) | 2.3 | The main benchmark |
| OSU Micro-Benchmarks | 7.5.2 | MPI latency, bandwidth and collective tests |
| sysbench | | CPU, memory and disk tests on single nodes |
| iperf3 | | TCP throughput tests |
| Slurm | 25.11 | Job scheduler. The controller runs on the head, `slurmd` on the workers. Uses munge for authentication |
| Docker | Head: 29.9.0 (Portainer). Workers: `docker.io` 29.1.3-0ubuntu4.1 (the same on all five workers) | Container runtime for the Docker comparison. One identical image, `hpl-bench:v1`, is served from a local registry on the head (port 5000). The head's engine is newer than the workers', so say so in the Docker results |
| Portainer (Docker container) | | Web interface for managing and inspecting Docker on the head |
| Duplicati (Docker container) | | Automatic backups of the head node's SSD to the backup HDD |
| NFS | | Shared storage: `/home/clusteruser`, `/apps` (read-only on workers) and `/data` |
| nginx | | Serves the autoinstall files and the offline package repository |
| dnsmasq, TFTP | | Network services for PXE boot of new nodes |
| chrony | | Time synchronization, so timestamps agree across nodes |
 
The workers have no direct internet access. Packages come from an offline apt repository on the head (`/srv/www/cluster-repo`).
 
### Hardware
| Node | Machine | CPU | Cores / threads | RAM (GB, as reported by the OS) | Network port | Storage |
| --- | --- | --- | --- | --- | --- | --- |
| gameserver (head) | Custom-built server | AMD Ryzen 7 5800X | 8 / 16 | 32 (DDR4-3200) | Gigabit built in (home-LAN uplink); gigabit TP-Link TG-3468 PCIe card (cluster subnet) | See the storage note below |
| node01 | HP Pavilion G6 (2012) | Intel Core i5-2430M | 2 / 4 | 7.2 | 100 Mbps built in; gigabit USB adapter on a USB 2.0 bus | 465.8 GB HDD (Hitachi HTS545050) |
| node02 | MacBook Pro 13" (2012) | Intel Core i5-3210M | 2 / 4 | 3.2 | Gigabit | 465.8 GB HDD (Toshiba MK5065GS) |
| node03 | Dell Inspiron 17 (2014) | Intel Core i3-4030U | 2 / 4 | 3.2 | 100 Mbps built in; gigabit USB adapter on a USB 3.0 bus | 465.8 GB HDD (Toshiba MQ01ABF0) |
| node04 | Dell OptiPlex 3060 | Intel Core i5-8500T | 6 / 6 | 14.9 | Gigabit | 232.9 GB SATA SSD (Samsung SSD 860) |
| node05 | HP EliteDesk 705 G4 Mini | AMD Ryzen 5 PRO 2400G | 4 / 8 | 6.2 | Gigabit | 465.8 GB HDD (HGST HTS725050A7) |
 
The two workers with USB Ethernet adapters (node01 and node03) also have their built-in ports cabled to the switch, used only for Wake-On-LAN. A USB 2.0 adapter limits node01's cluster link to roughly 300 Mbit/s in practice.
 
**Head node storage**
- System drive: 476.9 GB SSD (TEAM T253X2512G) with an EFI partition (1 GB), a boot partition (2 GB), and an LVM volume group. The root logical volume is 100 GB, and the remaining space in the volume group is unallocated.
- Local cloud storage: two 5.5 TB HDDs (model MB6000GEQUT) form a software RAID array (`md0`, 5.5 TB, the same size as one drive, so a mirror, RAID 1).
- Backups: a 1.8 TB HDD (Seagate ST2000DM001) holds a copy of the SSD, written automatically by a Duplicati container.
- Everything the cluster uses lives on the system SSD: the NFS exports (`/export/...`), `/apps`, `/data`, the package repository, and the Docker registry. Shared storage traffic to the workers comes off the SSD, not the HDD arrays.
 
The head's cluster-facing interface is the TG-3468 card (`enp4s0`, r8169 driver, 1000 Mb/s), and all MPI and NFS traffic is pinned to it. The head also runs its normal services (a game server, Nextcloud, monitoring, and others) as Docker containers. They are left running during benchmarks on purpose, so the head behaves like a real server managing a cluster.
 
### Other equipment
| Item | Model | Notes |
| --- | --- | --- |
| Network switch | TP-Link TL-SG108 | 8-port unmanaged gigabit desktop switch, 10/100/1000 Mbps auto-negotiating ports, store-and-forward, fanless. All nodes and the head's cluster-side port connect to it |
| UPS (head node) | CyberPower CP1000PFCLCD (the UPS software reports the model as CP1000PFCLCDa) | 1000 VA / 600 W, pure sine wave, line-interactive. All head node power results come from its load reading (`pwrstat`, sampled every 2 seconds and integrated into energy). The reading is the UPS output, so it excludes the UPS's own losses, and it moves in 1% steps of the rating (6 W) |
| Power meters (two) | MECHEER plug-in power meter (Amazon ASIN B0CBB118S4) | Shows watts, kWh, volts, amps, frequency, and power factor. Energy display step: 0.001 kWh (1 Wh). Stated accuracy: ±1% voltage, ±2% current, and power. Meter 1 was plugged into the wall and fed a power strip with the whole cluster (workers and switch) on it, for the full-cluster tests. Meter 2 was plugged into that power strip, and for the single-node tests each node (or the switch) was plugged into meter 2 on its own |
 
 
## Section 2: Build guides and repository layout
 
### Build guides
- **[Cluster_node_setup_guide.txt](Cluster_node_setup_guide.txt)**: step-by-step worker node provisioning, from BIOS settings to a verified, benchmarked node, with a troubleshooting list.
- **[Cluster_head_build_guide.txt](Cluster_head_build_guide.txt)**: head node build and recovery guide (disks, network, NFS exports, PXE and autoinstall, offline package repository, `/apps` builds, Slurm, Docker, UPS software, firewall) with a recovery procedure.
- TODO: benchmark runbook (the order tests are run in, prerequisites and where results go).
 
### Names used in this repository
The head node is called `gameserver` and the admin account `rhuyvaer`. You can change both to anything you want, but you must update each name everywhere below, on every node where it appears.
 
**Head node name (`gameserver`)**
1. The head itself: `/etc/hostname` (`sudo hostnamectl set-hostname NEWNAME`) and the `127.0.1.1 NEWNAME` line in `/etc/hosts`.
2. `/etc/hosts` on every node (head and all workers): the line for 192.168.10.1.
3. `~/hostfile` in the cluster user's home: the first line.
4. Slurm: `SlurmctldHost=gameserver(192.168.10.1)` in `/apps/slurm/etc/slurm.conf`, then restart `slurmctld` on the head and `slurmd` on every worker.
5. Scripts: `D1_NODES` in `hplbox/seriesd.conf`, the hostname pattern in the NFR3 scan in `reqcheck.sh`, and the usage examples in `bench.sh`. Most other scripts read the head's name from the machine itself and need no edit.
6. Repository configuration: `hosts/`, host entries or the domain in the dnsmasq files, `server_name` in the nginx files, and anything in `autoinstall/` or `pxe/` that names the head. NFS, the package repository and the registry are addressed by IP (192.168.10.1), so they keep working.
7. ssh known-hosts entries: after a rename, log in to the head once from each node as the cluster user and accept the new host key. The scripts use ssh without prompts and fail on an unknown key.
8. Old results keep the old name in their `host` and `config` columns (for example `only:gameserver`). Do not edit old rows. The energy report compares against `only:<current head name>`, so rename before collecting data or keep the two sets separate.
 
**Admin account name (`rhuyvaer`)**
1. `autoinstall/user-data`: the `username:` line (and the password hash), which creates the admin on every newly installed node.
2. Existing nodes: rename the account or create a new admin on each, move its home folder, copy the SSH keys, and keep it in the `sudo` group.
3. `sync.sh`: the `REPO_DIR` default path (`/local/rhuyvaer/cluster-config-repo`) and the `chown -R rhuyvaer:rhuyvaer` line.
4. `reqcheck.sh`: the `SYNC_REPO` default path, which holds the same repository path.
5. Messages and comments that print the name: `slurm_setup.sh`, `dockerimg.sh` and `bench/README.md`.
6. The written guides: every `ssh rhuyvaer@...` and `ssh-copy-id rhuyvaer@...` command.
7. Nothing in the sudoers rules for the cluster user depends on the admin name, but the new admin must be in the `sudo` group.
 
To find the places that apply to your cluster: `sudo grep -rIl 'gameserver' /etc /apps /srv /home/clusteruser --exclude-dir=results 2>/dev/null` (repeat with the admin name, and search the repository folder too). The cluster user name (`clusteruser`, UID 2001) appears in far more places (NFS paths, mounts, sudoers, scripts), so changing that one is a much bigger job.
 
### Repository layout
```text
README.md                         this file
Cluster_node_setup_guide.txt      worker provisioning guide
sync.sh                           copies scripts, configs, results, and snapshots into this repo (scans for secrets first)
autoinstall/                      Ubuntu autoinstall files (meta-data, user-data, vendor-data)
pxe/                              TFTP and PXE boot configuration
nginx/                            nginx configuration
nfs/                              NFS exports and client mounts
hosts/                            /etc/hosts and host-name files
build/                            build record: software versions
cluster/                          copy of the cluster user's home folder (/home/clusteruser: hostfile, HPL run files, shell setup)
scripts/                          setup and benchmark scripts (table below)
hplbox/                           Docker image files and scripts for the Docker comparison
results/                          bench_logs/, csv/ and screenshots/ (Section 4)
```
 
### Where things live on the cluster
```text
Head node (gameserver)
/export/home/clusteruser   NFS export, mounted on every node as /home/clusteruser
/export/apps               NFS export, mounted read-only on workers as /apps
/export/data               NFS export, mounted on every node as /data
/apps/                     shared software and the benchmark scripts
    openmpi, openblas      the shared MPI and BLAS builds
    slurm                  Slurm configuration and the setup script
    hplbox                 Docker image files
    src                    source tarballs
/data/                     results and logs (results/, cluster_logs/, energy_logs/, requirement_checks/, docker/)
/srv/www/cluster-repo      offline apt repository for the workers
/srv/www/autoinstall       autoinstall files served over HTTP
/srv/tftp                  PXE boot files
```
`/home/clusteruser` is an NFS mount shared by all nodes, so the cluster user's files, ssh keys and the HPL binary are the same everywhere. `clusteruser` has UID 2001 on every node, which keeps file ownership consistent over NFS.
 
### Scripts
| Script | Purpose |
| --- | --- |
| `cluster.sh` | Single entry point: `check`, `b`, `c`, `cs`, `e`, `f`, plus `start`, `status`, `stop`, `tail` for background runs |
| `setup_worker_nfs.sh` | Worker network and NFS setup |
| `slurm_setup.sh` | Install and check Slurm (`head`, `node`, `check`, `cleanup`) |
| `check_node.sh` | Sanity check of a node before testing |
| `bench.sh` | Series A single-node baselines |
| `netbench.sh` | Series B network and NFS tests |
| `clusterbench.sh` | Series C bare-metal scaling and tuning |
| `slurm_clusterbench.sh` | Series C repeated through Slurm |
| `dockerimg.sh`, `seriesd.sh`, `seriesd.conf` | Series D: build, deploy, and test the Docker image against bare metal |
| `energybench.sh`, `upsmeter.sh` | Series E power tests and the UPS energy meter |
| `reqcheck.sh` | Series F requirement checks |
 
## Section 3: Running the tests
Run everything as `clusteruser` from the head node, in `/apps`. The head's normal services keep running (see the head section), so check that nothing unusual is running before a long test.
 
| Series | What it tests | Command |
| --- | --- | --- |
| A | Single-node baselines: CPU, memory, disk, single-node HPL tuning, thermals | `bench.sh` |
| B | Network and NFS: link speed, TCP throughput, ping latency, MPI latency and bandwidth, contention | `./cluster.sh b b1 b2 b3 ...` |
| C | Bare-metal scaling, HPL tuning and network load during HPL | `./cluster.sh c ...` (through Slurm: `./cluster.sh cs ...`) |
| D | Docker versus bare metal | `./seriesd.sh ...` |
| E | Idle and loaded power, efficiency, boot time | `./cluster.sh e ...` |
| F | Functional and non-functional requirement checks | `./cluster.sh f` (the automatic checks) |
 
Run each script with no arguments to see its usage.
 
## Section 4: Results
Results come in three forms:
1. Raw CSV files with every result per node, plus a combined table (`cluster_results.csv`)
2. Text files with test parameters, node environment details, and raw tool output
3. Screenshots of test runs, showing what the expected terminal output looks like
 
### Layout
- `results/` has one folder per type: **bench_logs**, **csv**, and **screenshots**
- Text file names follow `YYYYMMDD_TIME_TEST#_TESTTYPE`
- `cluster_results.csv` columns: `date_time, host, test, config, metric, value, unit, notes`. Test IDs are A1 to A8, B1 to B7, C1 to C5, D1 to D5, E1 to E4, and F (verdict rows with PASS, FAIL, or MANUAL)
 
### Headline results
Summary of the capstone paper's findings. The full method, results, and limits are in the paper; the raw data behind each number is in `cluster_results.csv`.
 
The cluster consists of three laptops and two small desktops, all different, on an isolated gigabit network managed by a separate head node (Slurm 25.11, Open MPI 5.0.11, OpenBLAS, HPL 2.3, Docker).
 
- **Scaling is limited.** At a fixed problem size (N = 15,360), two workers (114.0 GFLOPS) were slower than the best single worker, node04 (133.4 GFLOPS). With the problem scaled to memory, three workers reached 200.6 GFLOPS, 18% above node04's 169.8 GFLOPS, but four and five workers did worse (182.1 and 138.9 GFLOPS).
- **The network is the likely bottleneck.** Round trips to the two USB-adapter machines (node01 and node03) took 1.5 to 3.1 ms, against 0.6 to 0.7 ms among the others. Thermal throttling on the oldest laptops also contributes. The tests do not separate the two causes.
- **A single modern desktop beats the cluster.** The head node reached about 297 GFLOPS at N = 15,360, versus 200.6 GFLOPS for the best cluster result. The head ran with its normal services (game server, Nextcloud, and others) left on.
- **Docker adds no detectable overhead on HPL.** Bridge-network throughput was 4 to 9% lower.
- **Slurm adds 11 to 27 seconds per job.**
- **Efficiency (estimated):** node04 delivers about 2.35 GFLOPS per watt and the two oldest laptops 0.73 and 0.88, against 1.28 for the head node. These are estimates from a shared power meter, based on stated assumptions.
- **Requirements:** all nine requirement checks (FR1 to FR4, NFR1 to NFR5) have a recorded PASS, covering scripted provisioning, MPI, NFS, scalability, fault tolerance, reproducibility, isolation, and safety. FR2 (rebuilding a wiped node from the guide) took 27 minutes with no manual steps; no target time was set in advance.
 
The cluster is practical to build and operate, but only its faster nodes contribute useful performance.
 
### Notes on reproducibility
- Every run starts from a cool, idle machine and uses the same pinned MPI settings.
- HPL parameters are tuned once (test C4), then frozen and reused in the Docker and power tests.
- Results from before a change (for example, the pre-tuning C runs) are relabeled `_default`, not deleted.
- `sync.sh` scans for passwords and keys before anything is committed.
