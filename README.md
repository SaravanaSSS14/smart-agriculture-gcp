# Smart Agriculture on GCP

[![CI](https://github.com/SaravanaSSS14/smart-agriculture-gcp/actions/workflows/ci.yml/badge.svg)](https://github.com/SaravanaSSS14/smart-agriculture-gcp/actions/workflows/ci.yml)

A cloud-native irrigation platform: soil sensors on many farms stream readings, a controller decides which plots
to water, alerts fire serverlessly, and a Flink job aggregates every farm in one-minute windows. Nine components on
Google Cloud, all infrastructure in **Terraform**, all cluster workloads deployed by **ArgoCD** from Git, and sensor
data spread across storage nodes with **consistent hashing**.

Built as a three-person group project for CS/SS G527 Cloud Computing (M.E. Computer Science, BITS Pilani, 2026).

## Architecture

```mermaid
flowchart LR
  S[Sensors / simulator] -- "REST POST /readings" --> TI[Telemetry Ingestion<br/>HPA 2-6]
  TI -- gRPC --> PM[Partition Manager<br/>hash ring, HPA 2-6]
  PM -- "gRPC, 3 replicas" --> SS[(Sensor Store x4<br/>StatefulSet, SQLite)]
  TI -- "Kafka readings" --> FL[Flink job<br/>Dataproc]

  IC[Irrigation Controller] -- REST --> FR[Farm Registry]
  IC -- REST --> SR[Sensor Registry]
  FR & SR --> SQL[(Cloud SQL<br/>Postgres, IAM auth)]
  IC -- "gRPC GetLatest" --> PM
  IC -- "Kafka irrigation" --> FL
  IC -- "Pub/Sub alerts" --> AF[Alert Service<br/>Cloud Run function]
  AF --> FS[(Firestore)]
  AF --> GCS[(Cloud Storage<br/>archive)]

  FL -- "Kafka results" --> FA[Farm Analytics]
  FA --> FS
```

```mermaid
flowchart LR
  Dev[Pull request] --> Main[GitHub main]
  Main -- "polls every 60 s" --> Argo[ArgoCD]
  Argo -- "sync + self-heal" --> GKE[GKE: 7 services, Prometheus, Grafana]
  TF[Terraform, 6 stacks] --> GCP[VPC, GKE, Dataproc, Cloud SQL, Firestore,<br/>Pub/Sub, Cloud Run, Secret Manager, IAM]
  SM[Secret Manager] -- "External Secrets Operator" --> GKE
```

| Component | Runs as | Job |
|---|---|---|
| Farm Registry | GKE Deployment | Farms, plots, crop moisture thresholds (Cloud SQL) |
| Sensor Registry | GKE Deployment | Sensors and the plot they belong to (Cloud SQL) |
| Irrigation Controller | GKE Deployment | Every 30 s: find dry plots, water them, raise alerts; cooldown in a Firestore transaction |
| Telemetry Ingestion | GKE Deployment + HPA | Public `POST /readings`; writes through the ring, publishes to Kafka |
| Partition Manager | GKE Deployment + HPA | Consistent-hash ring router: 100 virtual nodes per store, 3 replicas, 2-of-3 write quorum |
| Sensor Store | GKE StatefulSet x4 | One ring node each, own persistent disk |
| Alert Service | Cloud Run function | Pub/Sub alert to Firestore + archived JSON in Cloud Storage (idempotent) |
| Flink job | Dataproc (Flink 1.17) | Stateful 1-minute event-time windows per farm, Kafka in and out |
| Farm Analytics | GKE Deployment | Kafka `results` to Firestore; `GET /analytics/farms/{id}` |

Communication uses all three styles on purpose: **REST** for public and simple calls, **gRPC** for the hot internal
path, and **queues** (Kafka for the replayable data stream, Pub/Sub to trigger the serverless function).

## My part: infrastructure, GitOps and storage

I owned the platform the other services run on, plus three of the services.

**Terraform** (`infra/`): six stacks split by lifetime, so the expensive part can be destroyed after every session
without touching data.

| Stack | Creates | Lifetime |
|---|---|---|
| `bootstrap` | Project APIs, versioned remote-state bucket, budget | once |
| `foundation` | VPC with pod/service ranges, Artifact Registry, Cloud SQL + IAM DB users, Firestore, buckets, Pub/Sub, one least-privilege service account per workload | project |
| `kafka` | Aiven Kafka, topics, ACLs, mTLS client credentials into Secret Manager | project |
| `serverless` | Alert Service function and its Pub/Sub trigger | project |
| `cluster` | GKE (Dataplane V2, Workload Identity, autoscaling node pool), Dataproc, Workload Identity bindings | session |
| `platform` | ArgoCD and its four Applications (Helm) | session |

**GitOps** (`infra/platform/argocd.tf`, `k8s/`): ArgoCD tracks `main` and applies the `k8s/gke` Kustomize overlay
with automated sync, prune and self-heal. Images are tagged with the commit they were built from, so a deploy is a
one-line PR and a rollback is `git revert`. Nobody runs `kubectl apply`. The HPAs own the replica count
(`ignoreDifferences` on `/spec/replicas`), so self-heal and autoscaling don't fight.

**Secrets without secrets in Git:** pods log in to Cloud SQL with their Google identity (IAM database
authentication, no passwords exist). Kafka certificates and late-bound config go from Terraform to Secret Manager,
and the External Secrets Operator turns them into Kubernetes Secrets.

**Storage:** three products chosen by access pattern. Cloud SQL for relational registry data with foreign keys,
Firestore for documents and transactions (alerts, cooldowns, ring membership, analytics), Cloud Storage for the
alert archive.

**Problems solved along the way** (the full list is in [docs/p1-infrastructure-storage.md](docs/p1-infrastructure-storage.md)):

- Drift detection found that Dataproc adds three OAuth scopes to its VMs, which made every plan want to replace the
  cluster; declaring them in code made the plan clean without touching the running cluster.
- Deleting a GKE cluster directly leaves its load balancer and disks behind, still billed. `infra/scripts/down.sh`
  removes ArgoCD first, then the namespaces, then the cluster.
- ArgoCD `Application` CRDs don't exist at plan time, so the Applications are installed through the `argocd-apps` Helm chart.
- Postgres 16 on Cloud SQL defaults to the Enterprise Plus edition (no small machines); the stack pins `ENTERPRISE`.

## Results (measured on GKE, Nov 2026)

- **Autoscaling:** a k6 load test sent 42,401 writes; Partition Manager scaled 2 to 6 pods and back to 2.
- **Zero-downtime deploys:** a Partition Manager image change merged as a one-line PR rolled out in about 20 s with no failed requests.
- **Self-heal:** a manual `kubectl set env` was detected as OutOfSync in about 3 s and reverted about 9 s later.
- **Reproducible:** the whole cluster was destroyed and rebuilt several times; ArgoCD reconverged every workload from Git and `terraform plan` reported no changes on every stack.

![Grafana during the load test: requests, error rate, latency and HPA scale-out](docs/images/grafana-load-test-traffic-scaling.png)

## Run it

**Locally (no cloud account):** Docker Compose runs the services with Postgres and Kafka.

```bash
docker compose up --build -d
curl -s localhost:8081/farms              # Farm Registry
curl -s localhost:8084/healthz            # Telemetry Ingestion
```

**Tests:** every service is tested in its own virtualenv, the same way CI does.

```bash
tools/test_service.sh all                 # 93 Python unit tests across 7 services
(cd services/flink-job && mvn -B verify)  # Flink job
```

**On GCP:** build order is bootstrap, foundation, kafka, serverless, cluster, platform. `infra/scripts/up.sh` and
`down.sh` start and stop the hourly-billed part (about $0.40/hour). See [infra/README.md](infra/README.md).
ArgoCD's `repo_url` (`infra/platform/variables.tf`) points at the team's public repository; to deploy from a private
fork, change it and add the repository credential to ArgoCD.

## CI

[`.github/workflows/ci.yml`](.github/workflows/ci.yml) runs on every push and pull request, with no cloud credentials:
unit tests per service, the Flink build, a Docker build of every image, `terraform fmt` and `validate` for all six
stacks, a Kustomize build of both overlays, and a gitleaks scan of the full history.

## Repository layout

```
contracts/       .proto files, Kafka JSON schemas, REST specs: agreed first, shared by all services
infra/           Terraform stacks and the up/down session scripts
services/        one folder per service
k8s/             Kustomize base + gke and local overlays (ArgoCD deploys k8s/gke)
observability/   Grafana dashboards and alert rules
loadtest/        k6 scripts
docs/            design document and per-area write-ups
tools/           image build and push, registry seeding, sensor simulator, test runner
```

## Team

| Area | Who | Tasks |
|---|---|---|
| Infrastructure, GitOps, storage | **Saravanasudharsan S** | Terraform, ArgoCD, Cloud SQL / Firestore / Cloud Storage; Farm Registry, Sensor Registry, Irrigation Controller |
| Events and streaming | Pranav Harresh Vishwanathan | Serverless Alert Service, Kafka + Flink; Telemetry Ingestion, Farm Analytics |
| Partitioning, scaling, monitoring | Dhaduk Mrudul | Consistent-hash ring, GKE HPAs + k6, Prometheus, Grafana, logging; Partition Manager, Sensor Store |

The team worked contracts-first, through pull requests with review, and ArgoCD deployed only what was merged to `main`.
