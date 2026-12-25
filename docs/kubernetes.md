# Writing deployment.yaml

The image is the same in every environment. Kubernetes gives it its settings, and
Vault gives it its secrets, so neither is ever inside the image.

## 1. Pick a template

| Your project | Template |
|---|---|
| Server that reads its secrets from a file | [`api.yaml`](../templates/k8s/api.yaml) |
| Static website | [`website.yaml`](../templates/k8s/website.yaml) |
| Program that runs once and exits | [`job.yaml`](../templates/k8s/job.yaml) |
| Program that runs on a schedule | [`cronjob.yaml`](../templates/k8s/cronjob.yaml) |

Do not use a Deployment for a program that exits: Kubernetes would restart it
forever.

The templates do not include a Service or Ingress. A Deployment needs a Service
before anything can reach it.

## 2. Fill it in

Replace `my-app` everywhere with your project's name. Lines marked
`# per environment` differ between staging and production.

### Names and labels

```yaml
spec:
  selector:
    matchLabels:
      app: my-app
  template:
    metadata:
      labels:
        app: my-app
```

The two `app` labels must be the same: that is how the Deployment finds its pods. A
Service uses the same label. The selector cannot be changed later without deleting
the Deployment.

### Image

```yaml
image: registry.example.com/my-app:1.5.0
```

Use the exact name the build script prints: `staging-<commit>` on staging, and a
version such as `1.5.0` in production. Never use `latest`, because you could not tell
what is running. If the registry needs a login, add `imagePullSecrets` to the pod.

### Settings

- **API and jobs:** Vault writes them to a file, and `args` tells the program where
  it is. Change `args` if your program takes the path in another way.
- **Website:** `API_URL` is an environment variable. The image must read it when it
  starts. See [website settings](website-settings.md).

Anything in a website is visible to its visitors, so never give it a secret.

### Security

```yaml
securityContext:
  runAsNonRoot: true
```

The program may not run as root or gain more rights. The image needs a numeric user,
such as `USER 10001:10001`, because Kubernetes cannot check a user name. It also
needs a port of 1024 or higher.

### Readiness

Kubernetes sends traffic to a pod only after its readiness check passes, so visitors
do not hit a server that is still starting. The API template only checks that the port
is open. A health endpoint is better, because it can also check what the app needs,
such as its database:

```yaml
readinessProbe:
  httpGet:
    path: /healthz
    port: http
```

### CPU and memory

`requests` is what a pod is guaranteed, and `limits` is the most it may use. A pod
over its memory limit is killed; one over its CPU limit is only slowed down.

The numbers in the templates are starting points. Run `kubectl top pod` while the app
is busy, set `requests` near normal use, and leave room above the highest memory use
in `limits`.

## 3. Vault

Vault's agent runs in the pod, logs in, and writes the secrets to
`/vault/secrets/config.txt` before your program starts.

| Annotation (`vault.hashicorp.com/...`) | What it does |
|---|---|
| `agent-inject` | Turns the agent on |
| `agent-init-first` | Runs it before any other init container |
| `role` | The Vault role to log in with |
| `agent-service-account-token-volume-name` | Logs in with the token from this volume |
| `agent-inject-secret-config.txt` | Which secret to read, for the file `config.txt` |
| `agent-inject-template-config.txt` | What the file looks like |
| `agent-pre-populate-only` | Jobs only: fetch the secrets, then stop |

The token in the `vault-token` volume has `vault` as its audience and lasts an hour.
Unlike the pod's normal token, it cannot be used with Kubernetes itself.

These must exist first:

- the service account `my-app`, in the same namespace
- a Vault role that accepts that service account, namespace and the audience `vault`
- a Vault policy on that role that may read the secret's path
- the secret itself

In the template, `{{ .Data.data.database_password }}` is the key `database_password`
of the secret. Take every password from Vault this way. Settings that are not secret,
such as a host name, can be written directly.

The path appears twice, in `agent-inject-secret-config.txt` and inside the template.
Change both.

Most programs read the file only when they start. After changing a secret, run
`kubectl rollout restart deployment/my-app`.

## 4. What changes per environment

| | Staging | Production |
|---|---|---|
| Registry | staging registry | production registry |
| Image tag | `staging-<commit>` | `1.5.0` |
| Vault role and path | staging secrets | production secrets |
| Hosts, `API_URL` | staging addresses | production addresses |
| `replicas` | 1 is enough | 2 or more |

Keep one file per environment, such as `deployment.staging.yaml` and
`deployment.production.yaml`, and keep them in a private repo: they show your internal
addresses.

## 5. Deploy

```sh
kubectl diff -f deployment.production.yaml
kubectl apply -f deployment.production.yaml
kubectl rollout status deployment/my-app
```

Old pods keep running until the new ones are ready, so a version that never becomes
ready does not take the app down.

To go back, put the previous version in the file and apply it again. The file then
still says what is running, which it would not after `kubectl rollout undo`.

## 6. Jobs

- **A Job cannot be changed.** Give each run a new name, such as `my-app-1-5-0`, or
  delete the old one first. For a CronJob, just apply the new version; the next run
  uses it.
- **Vault runs only before the job.** Its agent normally keeps running next to the
  program, and the Job would then never finish.
- **A failed run is tried again twice.** Make sure that running the program twice does
  no harm, or set `backoffLimit: 0`.
- **Read the result** with `kubectl logs job/my-app-1-5-0`.

## 7. Stricter: pin the digest

A tag could be moved to another image; a digest cannot. The build script prints it:

```yaml
image: registry.example.com/my-app:1.5.0@sha256:<digest>
```

Kubernetes then runs exactly that image and ignores the tag. It is harder to read, so
use it where you need the certainty.

## 8. If it does not start

Run `kubectl get pods`, then `kubectl describe pod <name>`.

| What you see | Usual cause |
|---|---|
| `ImagePullBackOff` | Wrong image name or tag, or the registry needs a login |
| Stuck in `Init:0/1` | Vault login failed: check the role, path and service account with `kubectl logs <pod> -c vault-agent-init` |
| `CreateContainerConfigError` | The image runs as root, or its `USER` is a name instead of a number |
| Running, but not ready | The app uses another port, or accepts only local connections |
| `CrashLoopBackOff` | The program exits: see `kubectl logs <pod> --previous` |
| `OOMKilled` | The memory limit is too low |
