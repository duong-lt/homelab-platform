# homelab-platform

GitOps configuration of a three-node Kubernetes cluster running on three mini PCs at home.
The goal: Git is the single source of truth, and [Argo CD](https://argo-cd.readthedocs.io/) applies what is in this repo and reverts manual changes on the cluster.

## Architecture

Solid boxes are running today, dashed boxes and arrows are not in place yet.

```mermaid
flowchart TB
  git["Git repository"] --> argo
  bw["Bitwarden Secrets Manager"] --> eso
  subgraph k8s["Kubernetes cluster"]
    argo["Argo CD"]
    eso["External Secrets"]
    apps["Applications<br/>(podinfo as a demo)"]
    data["Persistent storage"]:::planned
    obs["Hubble · Prometheus · Alertmanager · Grafana"]
    edge["Gateway API<br/>HTTPS"]
    net["Cilium (eBPF, WireGuard between nodes) · kube-vip for the API address"]
    subgraph nodes["Every node: control plane + etcd + workloads"]
      n1["Node 1"]
      n2["Node 2"]
      n3["Node 3"]
    end
    argo --> apps
    eso -.-> apps
    apps -.-> data
    edge --> apps
    obs ~~~ net
    apps ~~~ net
    edge ~~~ net
    net --- nodes
  end
  obs --> chat["Chat channel<br/>phone notification"]
  data -.-> backup[("Backup outside the cluster")]:::planned
  n1 --- p1["Proxmox VE 1<br/>mini PC"]
  n2 --- p2["Proxmox VE 2<br/>mini PC"]
  n3 --- p3["Proxmox VE 3<br/>mini PC"]
  classDef planned stroke-dasharray: 5 5
```

| Layer | Choice | Status |
| --- | --- | --- |
| Hosts | 3 mini PCs, Proxmox VE cluster, one VM each | running |
| Kubernetes | kubeadm, 3 control-plane nodes that also run workloads, stacked etcd | running |
| API address | kube-vip | running |
| Networking | Cilium, replacing kube-proxy; pod traffic between nodes encrypted with WireGuard | running |
| Delivery | Argo CD, app-of-apps | running |
| Change control | Pull request into `main`, manifest validation in CI, branch ruleset | running |
| Demo app | podinfo in two environments: dev with one replica, prod with two replicas on different nodes | running |
| Ingress | Gateway API (Cilium), one shared Gateway, a route per app | running, HTTP inside the home network |
| TLS | cert-manager, Let's Encrypt (DNS-01) | running: one wildcard certificate on the shared Gateway, plus an internal CA |
| Secrets | External Secrets Operator, Bitwarden Secrets Manager | running; no app uses a secret yet |
| Observability | Prometheus and Alertmanager, two replicas each on different nodes; Grafana; Hubble; alerts sent to a chat channel | running; no log collection, nothing watches the cluster from outside |
| Backup | Copies outside the cluster, proven by a restore test | planned |

## Layout

| Path | Content |
| --- | --- |
| `bootstrap/` | The one manifest applied by hand on a new cluster |
| `clusters/homelab/infra/` | Platform side of this cluster: Argo CD `Application` per component, namespaces, limits for apps |
| `clusters/homelab/apps/` | One Argo CD `Application` per app and environment |
| `infra/` | Platform components: Argo CD, the shared Gateway, cert-manager, the secret store, public certificates, monitoring and alert rules |
| `apps/<name>/base/` | Deployment configuration of an app, the part every environment shares; source code lives in separate repos |
| `apps/<name>/overlays/<env>/` | What differs per environment: namespace, image tag, hostname, replica count |
| `ci/`, `.github/workflows/` | `ci/validate.sh` builds and checks every manifest; the workflow runs it on each pull request |

## Checked: Git is the source of truth

Checked on 2026-12-27 with podinfo:

- Scaled by hand to 5 replicas: Argo CD was back at the 2 replicas set in Git when checked 20 s later.
- Replica count changed from 2 to 3 in Git: the cluster followed without any command run against it.

## Checked: change control

Every change reaches `main` through a pull request that has to pass the `validate` check. The ruleset has no bypass, so this applies to the repository owner too.

Checked on 2026-12-29 with podinfo, one pull request per case:

| Case | Result |
| --- | --- |
| Push straight to `main` | Rejected by the ruleset |
| New setting, dev only | dev changed 2 min 47 s after the merge; prod kept its pods |
| Same setting promoted to prod | Both prod pods replaced 3 min 1 s after the merge; 401 requests during the rollout, none failed |
| Misspelled field in a manifest | `validate` failed and the merge button stayed locked |
| Image tag that does not exist | Passed `validate`; the new pod never started and the two old pods kept serving |
| Rollback by reverting that pull request | prod healthy again 109 s after the merge |

The broken version sat in prod for about 10 minutes. Over the 20 minutes covering it and the rollback, 1935 requests were sent (about one every 0.6 s, 2 s timeout) and none failed.

Not covered: CI does not ask the registry whether an image exists, and a version that starts and passes its readiness probe but misbehaves is not caught. A change under `apps/<name>/base/` reaches dev and prod in the same merge. `validate` downloads schemas the first time `ci/validate.sh` changes; one run failed on such a download and passed when run again, and since then the schemas are pinned to a commit, cached between runs, and a failed download is retried. `validate` still needs the network.

## Measured: losing one node

| Test (operator-initiated shutdown) | API unavailable | App requests failing intermittently |
| --- | --- | --- |
| VM holding the API address | 14.5 s | about 68 s |
| Whole physical host, not holding the API address | 0 s | about 49 s |

Writes succeeded once the lost node was marked NotReady, and the cluster recovered without manual repair in both tests. Measured with a three-replica nginx test app, every 0.5 s with a 1 s timeout, through the surviving nodes.

Not covered: sudden power loss and data integrity. In the VM test the API server on the node being shut down did not stop within 90 s and was killed.

## Checked: a lost node reaches the phone

An alert fires when a node stops answering its metrics endpoint for 2 minutes. Checked on 2026-12-31 by shutting down one physical host at a time (drain, stop the VM, power off) and waiting for the phone to ring.

| Host shut down | Alert firing | Delivered to the chat channel | Phone rang, at the latest |
| --- | --- | --- | --- |
| Holding one Alertmanager replica | 126 s | 157 s | 229 s |
| Holding one Prometheus replica, one Alertmanager replica and Grafana | 152 s | 183 s | 214 s |

The first two columns count from the moment the node was seen silent. The last column counts from the last metrics scrape the node answered and takes the latest second the ring could have happened, because the ring time was written down to the minute. The limit set for this test was 300 s.

In both runs exactly one notification arrived for the lost node, the demo app stayed reachable, and the alert cleared by itself after power-on: 16 s and 27 s after the node answered again.

Not covered: sudden power loss, and losing the whole cluster or the home network, where nothing is left to send an alert. After the drain, pods do not move back to the returning node by themselves. Grafana runs as one replica without a volume, so moving it logs everyone out. For up to an hour after the secrets operator moves to another node, the alert for a secret that fails to sync has no data to evaluate.

## Secret management

This repo is public, so it never holds a secret value, not even an encrypted one.

- Values live in Bitwarden Secrets Manager. Git only holds references: which secret an app needs, not what it contains.
- External Secrets Operator reads the values and creates the Kubernetes `Secret` objects in the cluster.
- One access token is given to a new cluster by hand. Everything else is fetched with it.

Status: running. Checked on 2026-12-27 by fetching a test secret into the cluster; the cluster's token can only read. No app uses a secret yet.

## Backup and recovery

| What | How it comes back |
| --- | --- |
| Platform and app configuration | Rebuilt from this repo |
| Secret values | Fetched again from Bitwarden Secrets Manager |
| Application data | Restored from a backup kept outside the cluster |

A backup counts only after a timed restore onto a fresh cluster. Until that test has passed, no app here holds real data.

Status: planned. Tool and storage location are not chosen yet.

## Known limits

- One router, one power line, one SSD per host.
- Control-plane nodes are shared with workloads.
- Storage will be local to each node: an app with data does not move to another node by itself.
- Metrics are kept on node-local scratch space for 7 days: a Prometheus replica that moves starts empty.
- No backup yet, see above.
