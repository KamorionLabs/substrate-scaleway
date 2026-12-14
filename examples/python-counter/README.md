# python-counter

A stateful counter in a few lines of Python, inlined in the actor template:
no image to build, a public image pinned by digest. Each `POST` increments
three counters, one per kind of state an actor snapshot keeps:

| Counter | Where | Survives a suspend with fidelity |
|---|---|---|
| `memory` | a Python variable | `MEMORY` |
| `rootfs` | `/rootfs-counter.txt` | `MEMORY`, `ROOTFS` |
| `volume` | `/data/counter.txt` (`durableDir`) | all |

```bash
kubectl apply -f workerpool.yaml
TOKEN=...   # a token kubectl ate accepts, see the main README
kubectl ate create atespace ate-demo-python --token-file $TOKEN
kubectl ate create actor-template -f actor-template.yaml --token-file $TOKEN
kubectl ate create actor demo-1 -a ate-demo-python --template python-counter --token-file $TOKEN
kubectl ate proxy actor demo-1 -a ate-demo-python --token-file $TOKEN &   # 127.0.0.1:8000

curl -X POST localhost:8000/      # memory=1 rootfs=1 volume=1
kubectl ate suspend actor demo-1 -a ate-demo-python --token-file $TOKEN
curl -X POST localhost:8000/      # resumes the actor: memory=2 rootfs=2 volume=2
```

Measured on Kapsule (PRO2-XS, gVisor): the request that wakes a suspended
actor returns in about 0.5 s, on another worker, with all three counters
intact.
