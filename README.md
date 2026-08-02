# Open pNFS — Community Edition

Parallel NFS on AWS, Azure or GCP, deployed into **your** cloud account with one
command. Stock in-kernel clients, open-source metadata server, ZFS data servers
backed by object storage.

## Quickstart

You need Terraform >= 1.0, an authenticated cloud CLI
(`gcloud auth login` · `aws configure` · `az login`) and an SSH key.

```bash
git clone https://github.com/zettalane-systems/open-pnfs-cloud.git
cd open-pnfs-cloud
```

### GCP

Project and zone default to your `gcloud` config.

```bash
./deploy-pnfs.sh --cloud gcp -k ~/.ssh/id_rsa -n mypnfs
```

### AWS

Region defaults to your `aws` config; `-z` pins an availability zone.

```bash
./deploy-pnfs.sh --cloud aws -k ~/.ssh/mykey.pem -n mypnfs -z us-east-1a
```

### Azure

```bash
./deploy-pnfs.sh --cloud azure -k ~/.ssh/id_rsa -n mypnfs \
    -g my-resource-group -l westus
```

Roughly five minutes end to end. The script deploys the storage pair, the client
and the metadata server, waits for the cluster to come up, then verifies it.

Mount it from any Linux client in the same network:

```bash
sudo mount -t nfs4 -o vers=4.2,nconnect=8 <MDS_IP>:/ /mnt/pnfs
```

## What gets deployed

<img alt="Open pNFS architecture" src="images/architecture-light.svg">

Community Edition is a **complete pNFS cluster** — a metadata server and two
data servers deployed in active-active HA to get you started.

| | |
|---|---|
| **1 × metadata server** | Lattice pNFS MDS with a co-located RonDB catalogue |
| **1 × MayaNAS HA pair** | two nodes, serving as `NFS DS-0` and `NFS DS-1`, each with its own ZFS pool and floating VIP |
| **1 × client** | for the built-in verification run |
| **Object storage** | the pool's data vdevs — S3, Blob or GCS buckets |

Everything lands in your account, in your VPC. ZettaLane runs no infrastructure
in this architecture: no call-home, no vendor VPC, no proxy.

## Pricing

Community Edition is free. The images carry no marketplace product code, plan or
licence code — there is nothing to subscribe to and nothing metered, and you pay
us nothing.

You pay your cloud provider for what the deployment uses:

| | |
|---|---|
| **Compute** | three instances at your chosen tier — two storage nodes and the MDS — plus the client, if deployed |
| **Block storage** | boot and metadata disks |
| **Object storage** | the pool's data vdevs — you pay for what you store |
| **Network** | egress and cross-zone transfer at your provider's rates |

`-s, --spot` cuts the compute line substantially and is fine for evaluation.

For production sizing, and what it costs per month on each cloud, talk to us.

## Options

| Flag | Default | |
|---|---|---|
| `--cloud` | — | `gcp`, `aws` or `azure` |
| `-k, --ssh-key` | — | SSH key path (public or private) |
| `-n, --cluster-name` | `lat` | Names every resource in the deployment |
| `-t, --tier` | `standard` | Performance tier — see below |
| `-b, --buckets` | per tier | Object buckets per pool — more buckets, more throughput |
| `-m, --machine-type` | per tier | Override the storage node size |
| `-p, --project-id` | CLI default | GCP project / Azure subscription |
| `-z, --zone` | CLI default | GCP zone / AWS availability zone |
| `-g, --resource-group` | — | Azure only |
| `-l, --location` | — | Azure only |
| `-s, --spot` | off | Spot/preemptible nodes for evaluation |
| `--skip-client` | | Storage and MDS only |
| `--skip-mds` | | Storage only |

### Performance tiers

| Tier | GCP | AWS | Azure |
|---|---|---|---|
| basic | n2-standard-4 | c6in.2xlarge | Standard_D8as_v6 |
| standard | n2-standard-8 | c6in.4xlarge | Standard_D16as_v6 |
| performance | n2-standard-16 | c6in.8xlarge | Standard_D32as_v6 |
| ultra | n2-standard-32 | c6in.16xlarge | Standard_D48as_v6 |

## Verifying it worked

The deploy runs the upstream pNFS test suite and checks the cluster itself. A
healthy run ends with:

```
PASS: 17  FAIL: 0  SKIP: 0  Total: 17
DS-OK
✓ DS distribution OK — every DS holds data
  pnfs_mds_nfs_op{op="read"}       0
  pnfs_mds_nfs_op{op="write"}      0
  pnfs_mds_nfs_op{op="layoutget"} 81
```

Those counters are the proof that pNFS is doing its job: the metadata server
handed out 81 layouts and served **zero** reads and writes. Every byte went
straight from client to data server.

## Tearing it down

```bash
./deploy-pnfs.sh --cloud gcp   -n mypnfs --destroy
./deploy-pnfs.sh --cloud aws   -n mypnfs --destroy
./deploy-pnfs.sh --cloud azure -n mypnfs --destroy -g my-resource-group -l westus
```

Pass the same `-n` you deployed with. This removes every resource the deployment
created, including the object storage buckets and their contents, so make sure
nothing you want is still on the filesystem.

Deployment state lives alongside the terraform modules in this working
directory. Keep it until you have destroyed the cluster — without it the
resources have to be removed by hand.

## Beyond Community Edition

Community Edition is complete and production-shaped — one MDS, two data servers,
HA on the storage pair. Larger deployments need more:

- **More data servers.** Throughput scales with the number of pairs; CE ships one.
- **Private deployments** with no public IPs, into an existing VPC.
- **Kubernetes** via CSI, and NVMe-oF block storage alongside file.
- **Support**, hardening and capacity planning.

### Work with our solution architects

Most teams arrive with a workload rather than a storage spec. We help you get
from one to the other:

- **Sizing and architecture review** — what your throughput, latency and
  capacity targets actually require, and what they will cost per month on each
  cloud.
- **Proof of concept** — a cluster built to your shape, running *your* data and
  *your* workload, with results measured against the storage you use today.
- **Workload tuning** — AI training and checkpointing, HPC scratch, media
  pipelines, analytics. The right layout, stripe width, record size and client
  mount options differ sharply between them.
- **Migration planning** — moving off an existing NFS filer or a managed
  parallel filesystem.

Tell us what you are building. [ZettaLane](https://www.zettalane.com/) is the
cloud storage substrate for AI workloads, and pNFS is one door into it:

- **MayaNAS** — parallel file and NAS on object storage, for training data and
  checkpoints. This repository deploys it.
- **MayaScale** — NVMe-oF block storage with CSI, for databases, vector stores
  and Kubernetes.
- **Zettabranch** — branchable Postgres, an isolated database instance per
  agent, on the same substrate.

Whatever shape your data takes, we have a substrate for it — and one team that
understands all three.

**Talk to us:** [zettalane.com](https://www.zettalane.com/) ·
[support@zettalane.com](mailto:support@zettalane.com) ·
[contact](https://www.zettalane.com/contact.html)

## License

The deploy tooling in this repository is Apache 2.0.

The metadata server is the open-source Lattice pNFS project
([pnfs-lattice.org](https://pnfs-lattice.org/)) — MIT, except
`src/catalogue/catalogue_rondb_shim.cpp`, which is GPL-2.0-only because it links
the RonDB / NDB API headers.

RonDB itself is GPL-2.0.

The data servers run [OpenZFS](https://openzfs.org/) (CDDL-1.0), and clients use
the in-kernel NFSv4.2 flex-files layout driver (GPL-2.0) that ships with Linux —
nothing to install.

MayaNAS is ZettaLane's own layer on top of ZFS: the object-backed vdevs, the
active-active failover and the management tooling. Community Edition images are
free to use, with no product code, plan or licence code, and nothing metered.
