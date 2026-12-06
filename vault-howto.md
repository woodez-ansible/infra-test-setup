# HashiCorp Vault: install and use

`vault01` (192.168.2.128) runs **HashiCorp Vault Community 2.2.2**, a single node with
integrated (Raft) storage. It stores secrets for you, for Ansible playbooks and for pods in
the Kubernetes cluster. Everything is built and configured from this repo.

> "Vault" here means **HashiCorp Vault**. "Ansible Vault" (`ansible-vault`, `.vault_pass`)
> is the separate tool that encrypts files in this repo. Files for HashiCorp Vault are
> named `hashivault*`, and their variables start with `hv_`.

- [1. At a glance](#1-at-a-glance)
- [2. How it's built](#2-how-its-built)
- [3. Install from scratch](#3-install-from-scratch)
- [4. Set up your Mac](#4-set-up-your-mac)
- [5. Store and read secrets](#5-store-and-read-secrets)
- [6. Secrets in Ansible playbooks](#6-secrets-in-ansible-playbooks)
- [7. Secrets for Kubernetes pods](#7-secrets-for-kubernetes-pods)
- [8. Operating Vault](#8-operating-vault)
- [9. Backup and recovery](#9-backup-and-recovery)
- [10. Troubleshooting](#10-troubleshooting)
- [11. Security notes](#11-security-notes)
- [12. Files](#12-files)

---

## 1. At a glance

| | |
|---|---|
| Address | **https://192.168.2.128:8200** (API, CLI and web UI) |
| Version | Vault Community **2.2.2**, apt-pinned to `2.2.*` and held |
| Storage | integrated Raft at `/opt/vault/data/raft`, on its own 20 GiB disk (`vdb`) |
| TLS | certificate signed by a private CA. Clients trust `files/hashivault/ca.crt`. Server cert valid until 2029-03-10; CA until 2036-12-03 |
| Seal | 5 key shares, 3 needed to unseal. **Unseals itself** on every start (boot, restart, crash) |
| Secrets engine | KV version 2 at `secret/` (keeps a history of each secret) |
| Audit log | `/var/log/vault/audit.log` on vault01, rotated daily, 14 days kept |
| Firewall | UFW on vault01: only 22 (SSH) and 8200 (Vault) are open |

**Who can log in, and what they can read:**

| Who | Login method | Policy | Can read |
|---|---|---|---|
| You | userpass, user **`kwood`** | `admin` | everything (full admin) |
| Ansible playbooks | AppRole **`ansible`** | `ansible-read` | `secret/ansible/*` |
| Pods in `k8s-deploy-demo` | kubernetes, role **`k8s-deploy-demo`** | `k8s-k8s-deploy-demo` | `secret/k8s/k8s-deploy-demo/*` |

So **where you put a secret decides who can read it**:

```
secret/ansible/<name>       Ansible playbooks (and you)
secret/k8s/<namespace>/<name>   pods in that namespace (and you)
anything else under secret/     only you
```

---

## 2. How it's built

```
Mac (this repo)                                  vault01 192.168.2.128 (Ubuntu 26.04)
──────────────                                   ────────────────────────────────────
vms/vault01.yml ──PR──> vm-gitops builds the VM   vault.service  (user vault)
                                                   ├─ /etc/vault.d/vault.hcl
playbooks/hashivault.yml ─────────────────────────>├─ /opt/vault/tls  tls.crt / tls.key
  install, TLS, config, firewall                  ├─ /opt/vault/data (vdb) ── raft/
                                                   └─ ExecStartPost=+/usr/local/sbin/vault-unseal
playbooks/hashivault-init.yml ────────────────────>     reads /etc/vault-unseal/keys (3 shares)
  init once, auto-unseal
  └─> playbooks/vars/hashivault-init.yml           Kubernetes 192.168.2.176
      (5 shares + root token, encrypted, local)    └─ kube-system/vault-auth (token reviewer)
playbooks/hashivault-config.yml ──────────────────> KV, audit, policies, auth methods
  └─> playbooks/vars/hashivault-approle.yml
      (Ansible's AppRole login, encrypted)
```

- **One VM, one node.** If vault01 is down, secrets are unavailable until it's back.
  Raft storage lets it grow to 3 nodes later.
- **Everything is code.** The playbooks are idempotent: re-running one changes only what
  differs, and a second run reports `changed=0`.
- **Auto-unseal.** Vault starts *sealed*: it can't decrypt its data until enough key
  shares are given. A systemd hook (`vault.service.d/unseal.conf`) runs `vault-unseal`
  after every start. It sends 3 shares from a root-only file on vault01 to the local API.
  See [Security notes](#11-security-notes) for what that trades away.

---

## 3. Install from scratch

Every step runs from the repo root on the Mac, with the venv active:
`source .venv/bin/activate`. The steps are in order.

### 3.1 The VM

1. Add `vms/vault01.yml`: 2 vCPU, 2 GiB RAM, 20 GiB root disk, plus
   `vm_extra_disks: [{size_gib: 20}]` for Vault's data. Disks can't be resized later, so
   size it now. Open a PR and merge it.
2. `vm-gitops` plans the build. Approve the **vm-build** deployment on the run page.
3. On the router, add a **DHCP reservation** for the MAC shown in the job summary
   (`52:54:00:90:92:92`, so the address stays 192.168.2.128). The TLS certificate and
   every client depend on that address.
4. Add the host to `inventory/hosts.yml` under `vault_servers`.

### 3.2 Install Vault

```bash
ansible-playbook playbooks/hashivault.yml
```

What it does:
1. Checks there's no swap, then formats `vdb` (ext4, label `vaultdata`, only if blank) and
   mounts it at `/opt/vault/data`.
2. Adds HashiCorp's apt repo. The signing key is checked by SHA-256 (fingerprint
   `D55C 0D1A C78A 8D81 26CB 631C FC9C A96A CA02 6560`). Installs `vault=2.2.2` and holds it.
3. Creates a private CA in `/etc/vault-ca` (key readable by root only), and issues
   vault01's certificate (SANs `192.168.2.128`, `127.0.0.1`, `vault01`, `localhost`).
   Copies the CA certificate to `files/hashivault/ca.crt`. On a later run, the
   certificate is re-issued if fewer than 30 days are left.
4. Writes `vault.hcl`: Raft storage, TLS listener on `:8200`, UI on, `disable_mlock`.
5. Enables UFW: allows 22 and 8200 only.
6. Checks that Vault answers over TLS from the Mac.

Vault is now **running but not initialized**.

### 3.3 Initialize and set up auto-unseal

```bash
ansible-playbook playbooks/hashivault-init.yml
```

1. **First run only:** `vault operator init` creates 5 key shares (3 unseal) and a root
   token. The output goes straight into `ansible-vault encrypt` and is saved as
   **`playbooks/vars/hashivault-init.yml`** (mode 0600, git-ignored). It's never printed
   or written anywhere in plain text.
2. Every run: writes 3 shares to `/etc/vault-unseal/keys` on vault01 (root, 0400), and
   installs `vault-unseal` and the systemd hook. Then it unseals.
3. It refuses to run if Vault is uninitialized but the file already exists, so it can't
   overwrite your keys. It also refuses if Vault is initialized but the file is missing.

> **Back up `playbooks/vars/hashivault-init.yml` now**, somewhere off the Mac (a password
> manager or an encrypted USB key). Back up `.vault_pass` separately: you need both to
> open it. Without the file, a vault01 that loses its key file can never be unsealed
> again.

### 3.4 Configure Vault

First, create your admin password file. Only you type it.

```bash
ansible-vault create playbooks/vars/hashivault-users.yml
# one line, 12+ characters:
# vault_hv_admin_password: <your password>
```

Then:

```bash
ansible-playbook playbooks/hashivault-config.yml
```

This playbook does the following:
- enables KV v2 at `secret/` and the file audit log
- writes the policies `admin`, `ansible-read` and `k8s-<namespace>`
- enables userpass, AppRole and kubernetes auth
- creates user `kwood`, AppRole `ansible` and the namespace roles
- creates the `vault-auth` service account in Kubernetes (`files/hashivault/k8s-vault-auth.yml`)
- writes two example secrets

On the first run, it also saves Ansible's AppRole login to
**`playbooks/vars/hashivault-approle.yml`** (encrypted, git-ignored: it stays on the Mac).

It finishes by logging in all three ways from the Mac and checking each login reads only
what its policy allows (6 checks, 200 or 403).

### 3.5 The root token (kept; revoking it is optional)

**Decision (2026-12-05): the root token is kept.** It stays valid, stored encrypted in
`playbooks/vars/hashivault-init.yml` with the unseal keys. It never expires and can do
anything in Vault, so that file needs even more care: back it up off the Mac and never
commit it. For daily use, log in as `kwood` (policy `admin`) instead.

To revoke it later:

```bash
ansible-playbook playbooks/hashivault-config.yml -e hv_revoke_root_token=true
```

That play runs only if every login check passed. Afterwards it confirms the token no
longer works. Later runs of `hashivault-config.yml` then log in as `kwood`. A new root
token can always be made from 3 unseal keys ([8.6](#86-get-a-root-token-again)).

### 3.6 Tools for playbooks that read Vault

Installed once (the playbooks above don't need them, only playbooks that read secrets):

```bash
source .venv/bin/activate
pip install -r requirements.txt                       # includes hvac==2.4.0
SSL_CERT_FILE=$(python -m certifi) ansible-galaxy collection install -r requirements.yml -p ./collections
```

---

## 4. Set up your Mac

**Trust the CA.** This is a one-time step, for the browser and the CLI:

```bash
sudo security add-trusted-cert -d -r trustRoot \
  -k /Library/Keychains/System.keychain files/hashivault/ca.crt
```

**Web UI:** open https://192.168.2.128:8200, choose the **Username** (userpass) method
and log in as `kwood`.

**CLI on the Mac** (optional): `brew install hashicorp/tap/vault`, then add this to your
shell profile:

```bash
export VAULT_ADDR=https://192.168.2.128:8200
export VAULT_CACERT=$HOME/projects/coding-repos/infra-test-setup/files/hashivault/ca.crt
```

**CLI on vault01** is ready to use. `/etc/profile.d/vault.sh` sets `VAULT_ADDR` and
`VAULT_CACERT` for every user: `ssh 192.168.2.128`, then `vault ...`.

**Log in** (the token is stored in `~/.vault-token`, valid 8 hours, 24 at most):

```bash
vault login -method=userpass username=kwood      # prompts for the password
vault token lookup                               # who am I, policies, time left
```

---

## 5. Store and read secrets

KV v2 commands take the path **without** `data/`: `vault kv put secret/ansible/db`.

```bash
# Write (creates a new version each time)
vault kv put secret/ansible/db username=app password='s3cret'

# Better for real secrets: keep the value out of your shell history
vault kv put secret/ansible/db password=-        # reads the value from stdin
vault kv put secret/ansible/tls cert=@server.pem  # reads the value from a file

# Change one key, keep the others
vault kv patch secret/ansible/db password=-

# Read
vault kv get secret/ansible/db                    # all keys, plus metadata
vault kv get -field=password secret/ansible/db    # one value, for scripts
vault kv get -format=json secret/ansible/db

# List and inspect
vault kv list secret/ansible
vault kv metadata get secret/ansible/db           # versions, created/deleted times

# Versions
vault kv get -version=1 secret/ansible/db
vault kv rollback -version=1 secret/ansible/db    # writes version 1 back as the newest
vault kv delete secret/ansible/db                 # soft delete of the latest version
vault kv undelete -versions=2 secret/ansible/db
vault kv destroy -versions=1 secret/ansible/db    # permanent, for one version
vault kv metadata delete secret/ansible/db        # permanent, the whole secret
```

In the UI: **Secrets Engines → secret/**, then browse or create a secret. Paths
work the same way.

**Where to put a secret** decides who can read it (see [the table in §1](#1-at-a-glance)).
Keep real secrets out of the two `example` paths; the checks use them.

---

## 6. Secrets in Ansible playbooks

Playbooks log in with the AppRole `ansible`. It can read **`secret/ansible/*`** only. Its
login and tokens work only from `192.168.2.0/24`, and tokens last 1 hour. The login
(role ID + secret ID) is in `playbooks/vars/hashivault-approle.yml`, encrypted.

The pattern, from `playbooks/hashivault-example.yml`:

```yaml
- hosts: localhost              # or any host: the task runs on the Mac
  vars_files:
    - vars/hashivault-approle.yml
  tasks:
    - name: Read secret/ansible/db
      community.hashi_vault.vault_kv2_get:
        url: https://192.168.2.128:8200
        ca_cert: "{{ playbook_dir }}/../files/hashivault/ca.crt"
        auth_method: approle
        role_id: "{{ vault_hv_approle_role_id }}"
        secret_id: "{{ vault_hv_approle_secret_id }}"
        engine_mount_point: secret
        path: ansible/db
      register: db
      delegate_to: localhost      # when the play targets other hosts
      no_log: true                # the result holds the secret

    - name: Use it
      ansible.builtin.debug:
        msg: "user is {{ db.secret.username }}"   # db.secret = the key/value pairs
```

Try it: `ansible-playbook playbooks/hashivault-example.yml`.

> **Use the module, not the lookup, on a Mac.** The `vault_kv2_get` *lookup* runs inside
> Ansible's forked worker. On macOS, the HTTP library's system-proxy check crashes that
> worker: `A worker was found in a dead state`. The module above runs in a fresh process
> and works. If you really want the lookup, run with `no_proxy='*' ansible-playbook ...`.

**Give playbooks a new area** (for example `secret/apps/*`): add a path block to
`files/hashivault/policies/ansible-read.hcl`, then re-run `hashivault-config.yml`.

---

## 7. Secrets for Kubernetes pods

A pod logs in with its **service account token**, which Kubernetes mounts in every pod.
Vault checks the token with the cluster, using the `vault-auth` service account in
`kube-system`. The role for namespace `<ns>` accepts **any service account in `<ns>`**
and grants policy `k8s-<ns>`: read `secret/k8s/<ns>/*`. Tokens last 1 hour.

**Add a namespace:** add it to `hv_k8s_namespaces` in `playbooks/hashivault-config.yml`,
then re-run it. That creates the role and the policy.

**Store a secret for a namespace:**

```bash
vault kv put secret/k8s/k8s-deploy-demo/app api_key=-
```

**Read it from inside a pod** (plain HTTP calls; works from any image with `curl`):

```bash
CA=/path/to/ca.crt     # mount files/hashivault/ca.crt from a ConfigMap (below)
JWT=$(cat /var/run/secrets/kubernetes.io/serviceaccount/token)
TOKEN=$(curl -s --cacert $CA https://192.168.2.128:8200/v1/auth/kubernetes/login \
  -d "{\"role\":\"k8s-deploy-demo\",\"jwt\":\"$JWT\"}" | sed 's/.*"client_token":"\([^"]*\)".*/\1/')
curl -s --cacert $CA -H "X-Vault-Token: $TOKEN" \
  https://192.168.2.128:8200/v1/secret/data/k8s/k8s-deploy-demo/app
# -> {"data":{"data":{"api_key":"..."},"metadata":{...}}}
```

To give pods the CA certificate, create a ConfigMap and mount it:
`kubectl -n k8s-deploy-demo create configmap vault-ca --from-file=ca.crt=files/hashivault/ca.crt`.

**Test from the Mac** without a pod (this is what the playbook's check does):

```bash
JWT=$(kubectl -n k8s-deploy-demo create token default --duration=10m)
vault write auth/kubernetes/login role=k8s-deploy-demo jwt="$JWT"
```

> **Not installed (decided to wait until an app needs it):** a delivery tool that puts
> secrets into pods automatically, either the **Vault Agent Injector** or the
> **Vault Secrets Operator** (both installed by Helm). Until then, apps log in as above.

---

## 8. Operating Vault

### 8.1 Status and logs

```bash
vault status                                 # Sealed false = serving; Version; Storage raft
ssh 192.168.2.128 'systemctl status vault'
ssh 192.168.2.128 'sudo journalctl -u vault -n 50'          # includes vault-unseal lines
ssh 192.168.2.128 'sudo tail -n 5 /var/log/vault/audit.log' # JSON, one line per request
curl -s --cacert files/hashivault/ca.crt https://192.168.2.128:8200/v1/sys/health
# HTTP 200 active and unsealed, 503 sealed, 501 not initialized
```

The audit log records every request and response. Tokens and secret values in it are
**HMAC-hashed**, not readable.

### 8.2 Restart, reboot, unseal

- `sudo systemctl restart vault` or a reboot: Vault comes back **unsealed** by itself,
  usually within about 8 s. The journal shows `vault-unseal: unsealed`.
- If it stays sealed, run the hook by hand and read its message:
  `ssh 192.168.2.128 'sudo /usr/local/sbin/vault-unseal'`.
- If `/etc/vault-unseal/keys` is missing or wrong, re-run
  `ansible-playbook playbooks/hashivault-init.yml`. It rewrites the file from your
  encrypted `hashivault-init.yml`.
- To unseal by hand, run `vault operator unseal` 3 times with 3 different shares from
  `ansible-vault view playbooks/vars/hashivault-init.yml`. Do it in a terminal only.

### 8.3 Change configuration

Edit the playbook, template or policy file, then re-run the playbook it belongs to:

| Change | Where | Re-run |
|---|---|---|
| Vault server settings | `templates/hashivault/vault.hcl.j2` | `hashivault.yml` (restarts Vault; it unseals itself) |
| A policy | `files/hashivault/policies/*.hcl`, `templates/hashivault/k8s-namespace-policy.hcl.j2` | `hashivault-config.yml` |
| A Kubernetes namespace | `hv_k8s_namespaces` in `hashivault-config.yml` | `hashivault-config.yml` |
| AppRole token lifetimes or CIDR | vars and the AppRole task in `hashivault-config.yml` | `hashivault-config.yml` |

### 8.4 Passwords and credentials

- **Your `kwood` password:** `ansible-vault edit playbooks/vars/hashivault-users.yml`,
  then re-run `hashivault-config.yml`. It sees that the login fails with the new
  password and updates it.
- **New AppRole secret ID** (if the old one may have leaked):
  ```bash
  vault list auth/approle/role/ansible/secret-id                      # accessors
  vault write auth/approle/role/ansible/secret-id-accessor/destroy secret_id_accessor=<accessor>
  mv playbooks/vars/hashivault-approle.yml /tmp/old-approle.yml        # then delete it
  ansible-playbook playbooks/hashivault-config.yml                     # writes a new one
  ```
- **Kubernetes reviewer token:** if you delete the `vault-auth-token` secret, re-running
  `hashivault-config.yml` re-creates it and re-configures Vault.

### 8.5 Upgrade Vault

1. Read the [changelog](https://github.com/hashicorp/vault/blob/main/CHANGELOG.md),
   especially **BREAKING CHANGES** for every version you skip.
2. Take a snapshot ([9.1](#91-snapshots)).
3. Set `hv_version` (and `hv_series` for a new minor version, such as `2.3`) in
   `playbooks/hashivault.yml`, then run it. apt upgrades the held package, Vault restarts,
   and it unseals itself.
4. `vault status` shows the new version.

> Since 2.0, policy paths that name a user or role match the **lowercase** name only.
> Keep user, role and policy names lowercase.

### 8.6 Get a root token again

The root token from initialization is kept (§3.5). To use it, in a terminal only:
`ansible-vault view playbooks/vars/hashivault-init.yml` (`root_token`), then
`vault login` and paste it. Log out afterwards: `rm ~/.vault-token`.

If it has been revoked and you need one, for example because the `admin` policy broke,
make a new one from 3 unseal key shares:

```bash
vault operator generate-root -init          # prints a nonce and a one-time password (OTP)
vault operator generate-root -nonce=<nonce> # run 3 times; paste a different share each time
vault operator generate-root -decode=<encoded token> -otp=<otp>
# ... fix things, then:
vault token revoke <root token>
```

---

## 9. Backup and recovery

### 9.1 Snapshots

> **Not automated yet.** A daily snapshot timer is the next planned step (Phase 5). Until
> then, take one by hand before risky changes.

```bash
vault login -method=userpass username=kwood
vault operator raft snapshot save vault-$(date +%F).snap    # needs the admin policy
```

A snapshot holds all of Vault's data, **encrypted**. Restoring one needs the unseal keys
from the time it was taken.

### 9.2 What to keep safe, and where

| What | Where | Needed for |
|---|---|---|
| `playbooks/vars/hashivault-init.yml` | your checkout (git-ignored). **Back it up off the Mac** | the **root token** (kept, §3.5), unsealing if vault01's key file is lost, restoring a snapshot |
| `.vault_pass` | your checkout (git-ignored). **Back it up separately** | opening any encrypted file in this repo |
| `playbooks/vars/hashivault-users.yml` | encrypted, can be committed | your `kwood` password |
| `playbooks/vars/hashivault-approle.yml` | your checkout only (encrypted, git-ignored) | Ansible's AppRole login. If lost, re-issue it (§8.4) |
| Snapshots | wherever you saved them | restoring data |

### 9.3 Recover from...

| Situation | What to do |
|---|---|
| Vault sealed after a restart | [8.2](#82-restart-reboot-unseal) |
| `/etc/vault-unseal/keys` lost | `ansible-playbook playbooks/hashivault-init.yml` |
| TLS certificate close to expiry | re-run `hashivault.yml`: it re-issues when fewer than 30 days are left, and reloads Vault without sealing it |
| vault01 lost, snapshot available | rebuild the VM (§3.1), then run `hashivault.yml`. Move the old `hashivault-init.yml` aside, run `hashivault-init.yml` (a new, empty Vault), then `vault operator raft snapshot restore -force <file>`. The restored data uses the **old** unseal keys: put the old `hashivault-init.yml` back and re-run `hashivault-init.yml`. Clients need the new `ca.crt` if the CA was recreated |
| Admin password forgotten | log in with the root token ([8.6](#86-get-a-root-token-again)), then set a new password (§8.4) |

---

## 10. Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `x509: certificate signed by unknown authority` | The client doesn't trust the private CA. Set `VAULT_CACERT` or `--cacert` to `files/hashivault/ca.crt`, or trust it on the Mac (§4) |
| `Error loading CA File: ... permission denied` on vault01 | `/opt/vault/tls` belongs to the `vault` user only. Use `/usr/local/share/ca-certificates/vault01-ca.crt`, which `/etc/profile.d/vault.sh` already does |
| `Vault is sealed` / HTTP 503 | §8.2 |
| `permission denied` / HTTP 403 | The token's policy doesn't cover that path. Check `vault token lookup` (policies) and §1 (who reads what). KV v2 API paths include `data/`: `secret/data/ansible/x` |
| AppRole login or its token is refused from some machine | AppRole logins and tokens work only from `192.168.2.0/24` (`secret_id_bound_cidrs`, `token_bound_cidrs`) |
| Ansible: `A worker was found in a dead state` | the lookup on macOS (§6). Use the module, or `no_proxy='*'` |
| Kubernetes login: `permission denied` | Wrong role for the namespace (role = namespace name), or the namespace isn't in `hv_k8s_namespaces`. `vault read auth/kubernetes/role/<ns>` |
| Kubernetes login fails for every namespace (TokenReview errors in `journalctl -u vault`) | The `vault-auth` service account, its token secret or its binding is missing or changed. Re-run `hashivault-config.yml` |
| A mixed-case policy rule stopped matching | Vault 2.x matches policy paths in lowercase (§8.5) |
| Requests hang or fail; disk full | If the audit log can't be written, Vault refuses requests. `df -h /var/log` on vault01; logrotate keeps 14 days |
| `hashivault-init.yml` refuses to run | It protects the keys. Uninitialized + file exists: move the old file aside. Initialized + file missing: restore it from your backup |

---

## 11. Security notes

- **Auto-unseal (accepted trade-off).** 3 unseal shares are on vault01 itself, next to
  the data. Anyone with root on vault01, **or root on compute02** (which can read the
  VM's disk), can read every secret. compute02 also runs the GitHub runner, so anyone
  who can merge to `master` can effectively reach Vault's data. Vault still adds
  encryption in transit, per-client policies and an audit log. For protection against
  host compromise, switch to manual unseal: delete `/etc/vault-unseal/keys` and the
  `unseal.conf` drop-in, and unseal by hand (§8.2).
- **LAN only.** Never forward port 8200 on the router. UFW on vault01 allows only 22 and 8200.
- **No secrets in the repo in plain text.** Keys, tokens, passwords and AppRole IDs live
  only in Ansible-Vault-encrypted files. The playbooks pass them to Vault on stdin, in
  `no_log` tasks, never on a command line.
- **The root token is kept** (§3.5): unlimited and non-expiring. Whoever can open
  `playbooks/vars/hashivault-init.yml` (the file + `.vault_pass`) owns Vault. Revoke it
  any time with `-e hv_revoke_root_token=true`.
- **Admin access** is the `kwood` userpass login (`admin` policy = full access). Keep the
  password strong. Tokens expire after 8 h (max 24 h).
- **Least privilege for machines.** Ansible reads only `secret/ansible/*`; each
  Kubernetes namespace reads only `secret/k8s/<ns>/*`.

---

## 12. Files

| File | Purpose |
|---|---|
| `vms/vault01.yml` | VM spec (2 vCPU, 2 GiB, 20 GiB + 20 GiB data disk) |
| `inventory/hosts.yml` | `vault_servers: vault01` |
| `playbooks/hashivault.yml` | install, TLS, config, firewall (§3.2) |
| `playbooks/hashivault-init.yml` | initialize once, auto-unseal (§3.3) |
| `playbooks/hashivault-config.yml` | KV, audit, policies, auth methods, checks, root revoke (§3.4–3.5) |
| `playbooks/hashivault-example.yml` | reading a secret from a playbook (§6) |
| `templates/hashivault/vault.hcl.j2` | server config |
| `templates/hashivault/vault-unseal.sh.j2` | `/usr/local/sbin/vault-unseal` |
| `templates/hashivault/k8s-namespace-policy.hcl.j2` | `k8s-<ns>` policy |
| `files/hashivault/policies/*.hcl` | `admin`, `ansible-read` policies |
| `files/hashivault/k8s-vault-auth.yml` | token-reviewer service account in Kubernetes |
| `files/hashivault/ca.crt` | private CA certificate (public; clients trust it) |
| `playbooks/vars/hashivault-init.yml` | **unseal keys + root token, encrypted, git-ignored: back up** |
| `playbooks/vars/hashivault-users.yml` | your admin password, encrypted |
| `playbooks/vars/hashivault-approle.yml` | Ansible's AppRole login, encrypted, git-ignored (local only) |
| `requirements.yml`, `requirements.txt` | `community.hashi_vault`, `hvac` (§3.6) |

On vault01:

| Path | What |
|---|---|
| `/etc/vault.d/vault.hcl` | server config (from the template) |
| `/etc/systemd/system/vault.service.d/unseal.conf` | runs `vault-unseal` after every start |
| `/etc/vault-unseal/keys` | 3 unseal shares (root, 0400) |
| `/etc/vault-ca/` | CA certificate and key (root only) |
| `/opt/vault/tls/` | server certificate and key (`vault` user only) |
| `/opt/vault/data/raft/` | Vault's data (on `vdb`) |
| `/var/log/vault/audit.log` | audit log (rotated daily, 14 kept) |
| `/etc/profile.d/vault.sh` | `VAULT_ADDR` / `VAULT_CACERT` for the CLI |
