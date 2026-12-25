# yarilo-postfix

Postfix relay stack for the yarilo mail platform. Ships four deployment types from a single Docker image, each controlled by `RELAY_TYPE`.

## Architecture

rspamd integrates with Postfix via the **milter protocol** (TCP `:11332`). Postfix calls rspamd during SMTP session processing — rspamd is not a proxy in the delivery chain. Each type has its own rspamd instance with a type-specific config.

```
MX
  Internet ──► Postfix :25
                  │  milter
                  ├──────────► rspamd-mx :11332
                  │            (spam scan, RBL checks)
                  │            returns: accept / reject / add_header
                  │
                  └── accept ──► yarilo-lmtp :24

MTA
  User ──► Postfix :587
            │  SASL auth
            ├──────────────────► yarilo-sasl-login :12345
            │  milter
            ├──────────► rspamd-mta :11332
            │            (outbound scan, DKIM sign)
            │
            ├── local domain ──► yarilo-lmtp :24
            └── external     ──► relayhost / direct

FWD (with relay-fwd-out)
  yarilo Sieve ──► relay-fwd :587 (SASL, TLS)
                     │  milter
                     ├──────────► rspamd :11332 (spam, viruses)
                     │
                     ├── local domain ──► yarilo-lmtp :24 (no signature, no SRS)
                     └── other ──► relay-fwd-out :587 (SASL, TLS from the internal CA)
                                     │  milter, in this order
                                     ├──────────► srs-milter :8894 (envelope sender: local domains kept, others SRS)
                                     ├──────────► dkim-milter-fwd :8891 (yarilo's own mail only), arc-milter :8893 (redirects only)
                                     └──────────► external MX

  Bounce to SRS0=...@<SRS domain> ──► relay-fwd-out :25 (the SRS domain's MX, its own address)
                                        │  milter
                                        ├──────────► srs-milter :8894 (refused at RCPT unless it turns back)
                                        └──────────► original sender
```

## Components

| Deployment | Port | Function |
|:---|:---|:---|
| `relay-mx` | 25 | Inbound MX — spam/RBL scan, LMTP delivery to yarilo |
| `relay-mta` | 587 | Submission — SASL auth via yarilo-sasl-login, DKIM sign |
| `relay-fwd` | 587 | Sieve sender's entry: rspamd, local domains by LMTP; with `fwdOut.enabled` the rest to relay-fwd-out, otherwise it signs and rewrites itself |
| `relay-fwd-out` | 587, 25 | Forwarded mail out: SRS for senders outside the local domains (srs-milter), DKIM sign (dkim-milter-fwd), ARC seal (arc-milter), rate limit; relay-fwd is its only client on 587. With an SRS domain, that domain's MX on 25, on an address of its own |
| `relay-rspamd-mx` | 11332/11334 | rspamd instance for MX |
| `relay-rspamd-mta` | 11332/11334 | rspamd instance for MTA |
| `relay-rspamd-fwd` | 11332/11334 | rspamd instance for FWD |

## Docker image

One image, behaviour controlled by `RELAY_TYPE`:

```sh
docker run -e RELAY_TYPE=mx   ghcr.io/yarilomail/yarilo-postfix:latest
docker run -e RELAY_TYPE=mta  ghcr.io/yarilomail/yarilo-postfix:latest
docker run -e RELAY_TYPE=fwd  ghcr.io/yarilomail/yarilo-postfix:latest
docker run -e RELAY_TYPE=fwd-out ghcr.io/yarilomail/yarilo-postfix:latest
```

## Environment variables

### Common (all types)

| Variable | Default | Description |
|:---|:---|:---|
| `MAIL_DOMAIN` | `example.com` | Primary domain |
| `MAIL_HOSTNAME` | `mail.example.com` | SMTP banner hostname |
| `MAIL_MYNETWORKS` | `127.0.0.0/8` | Trusted networks of this relay: clients that relay-mx and relay-fwd accept without a login, and that skip the policyd hook and the connection limits of relay-mx. The chart gives relay-fwd `fwd.mynetworks` when it is set, and `mail.mynetworks` to the other relays. Do not put node or load-balancer addresses here |
| `MAIL_DOMAINS` | `$MAIL_DOMAIN` | Space-separated virtual domains |
| `DB_DRIVER` | `mysql` | The user database: `mysql` or `pgsql`, for every lookup of the relay. Another value stops the relay at start |
| `MYSQL_HOST` | `localhost` | Database host, `host` or `host:port`; for both drivers (the name is kept) |
| `MYSQL_USER` | `postfix` | Database user, both drivers |
| `MYSQL_PASSWORD` | — | Database password, both drivers |
| `MYSQL_DBNAME` | `yarilo` | Database name, both drivers |

### MX

| Variable | Default | Description |
|:---|:---|:---|
| `LMTP_HOST` | `yarilo-lmtp` | yarilo-lmtp service hostname |
| `LMTP_PORT` | `24` | yarilo-lmtp port |
| `RSPAMD_ADDR` | `localhost:11332` | rspamd milter address |
| `RBL_RESTRICTIONS` | — | Extra `smtpd_recipient_restrictions` entries |

relay-mx sets connection limits for each client: `smtpd_client_connection_count_limit = 50`, `smtpd_client_connection_rate_limit = 30` and `smtpd_client_message_rate_limit = 100`. These limits do not apply to a client in `MAIL_MYNETWORKS`, because Postfix exempts `$mynetworks` through `smtpd_client_event_limit_exceptions`. The policyd hook also does not apply to such a client, because `permit_mynetworks` comes before it.

### MTA

| Variable | Default | Description |
|:---|:---|:---|
| `LMTP_HOST` | `yarilo-lmtp` | yarilo-lmtp service hostname |
| `LMTP_PORT` | `24` | yarilo-lmtp port |
| `SASL_LOGIN_ADDR` | `yarilo-sasl-login:12345` | yarilo-sasl-login address |
| `RSPAMD_ADDR` | `localhost:11332` | rspamd milter address |
| `MAILFROM_MILTER_ADDR` | — | mailfrom-milter, after rspamd and before the signer, `default_action=tempfail` |
| `DKIM_MILTER_ADDR` | — | DKIM signer, `default_action=tempfail` |

`smtpd_sender_restrictions` is `reject_authenticated_sender_login_mismatch` alone, so an authenticated client in `mynetworks` is held to it too. `smtpd_sender_login_maps` reads the MySQL tables: a login owns its own `mailbox` address and every active `alias` row that names it in `goto` (a list counts, a `goto` that is another alias is not followed, a catch-all gives nothing). Sending as an alias stays within the login's domain: a `goto` naming a login in another domain passes this map, and mailfrom-milter refuses it. yarilo's `identity_aliases` should be built by the same rule, in the login's domain, so a JMAP identity is never refused here.

### FWD

| Variable | Default | Description |
|:---|:---|:---|
| `RSPAMD_ADDR` | `localhost:11332` | rspamd milter address |
| `DKIM_MILTER_ADDR` | — | DKIM signer; must be empty with `FWD_OUT_ADDR` |
| `LMTP_ADDR` | — | `host:port` of yarilo's LMTP; if set, local domains are delivered there |
| `SASL_USER`, `SASL_PASSWORD` | — | the Sieve sender's login on 587 |
| `FWD_OUT_ADDR` | — | `host:port` of relay-fwd-out; mail for other domains goes there |
| `FWD_OUT_SASL_USER`, `FWD_OUT_SASL_PASSWORD` | — | relay-fwd's login on relay-fwd-out; the certificate is verified against `ca.crt` of relay-fwd's own TLS secret |

### FWD-OUT

| Variable | Default | Description |
|:---|:---|:---|
| `SASL_USER`, `SASL_PASSWORD` | required | the one account allowed in on 587 (relay-fwd's) |
| `DKIM_MILTER_ADDR` | — | DKIM signer (dkim-milter-fwd), `default_action=tempfail` |
| `SRS_MILTER_ADDR`, `SRS_DOMAIN` | — | together or not at all: srs-milter first in the milter list on 587, and on 25 a listener for the SRS domain alone with srs-milter as its only milter; both `default_action=tempfail` |
| `ARC_MILTER_ADDR` | — | ARC sealer (arc-milter), after the DKIM signer, `default_action=tempfail` |
| `RATE_LIMIT` | `0` | messages per minute from relay-fwd, all mailboxes together; 0 is off |

Port 25 is not opened; a TLS secret is required.

## User database

The relays read the yarilo user database, MySQL or PostgreSQL (`db.driver`). Each lookup is a file `/etc/postfix/<driver>-<name>.cf` that the relay writes at start; the queries are one text for both databases. `active = '1'` compares with a numeric and a boolean column alike.

| Lookup | File | Relays | Query |
|:---|:---|:---|:---|
| domains | `domains` | relay-mx, relay-mta, relay-fwd (with `fwd.lmtpAddr`) | `SELECT domain FROM domain WHERE domain='%s' AND active='1'` |
| aliases | `aliases` | relay-mx, relay-mta | the alias row of the address, else the mailbox itself, else the catch-all `@domain` row (below) |
| mailboxes | `mailbox` | relay-mx | `SELECT username FROM mailbox WHERE username='%s' AND active='1'` |
| senders | `sender-login` | relay-mta | `SELECT username FROM mailbox WHERE username='%u@%d' AND active='1' UNION ALL SELECT goto FROM alias WHERE address='%u@%d' AND active='1'` |

```sql
-- aliases: a mailbox needs no alias row to itself; an alias row of a
-- mailbox (a forward) still wins over the mailbox
SELECT goto FROM alias WHERE address='%s' AND active='1'
UNION ALL SELECT username FROM mailbox WHERE username='%s' AND active='1'
  AND NOT EXISTS (SELECT 1 FROM alias WHERE address='%s' AND active='1')
UNION ALL SELECT goto FROM alias WHERE address='@%d' AND active='1'
  AND NOT EXISTS (SELECT 1 FROM alias WHERE address='%s' AND active='1')
  AND NOT EXISTS (SELECT 1 FROM mailbox WHERE username='%s' AND active='1')
```

Required tables: `domain (domain, active)`, `alias (address, goto, active)`, `mailbox (username, active)`. The database user needs `SELECT` on the three.

TLS to the database: MySQL files carry `tls_verify_cert = no`. PostgreSQL has TLS only in a connection URI, so a pgsql file holds `hosts = postgresql://<user>:<password>@<host>/<dbname>?sslmode=prefer`, the user, password and database name percent-encoded; with a URI, Postfix ignores the separate `user`, `password` and `dbname` settings. policyd reads aliases with the same order (its `alias_sql_query`).

## Helm

```sh
# Deploy to yarilo-relay namespace
helm upgrade --install yarilo-relay helm/ \
  -n yarilo-relay --create-namespace \
  -f helm_values/values-sandbox.yaml
```

### Key values

| Path | Default | Description |
|:---|:---|:---|
| `mx.enabled` | `false` | Enable MX deployment |
| `mta.enabled` | `false` | Enable MTA deployment |
| `fwd.enabled` | `false` | Enable FWD deployment |
| `fwd.mynetworks` | `127.0.0.0/8 10.0.0.0/8` | Trusted networks of relay-fwd alone, in place of `mail.mynetworks`: clients in them hand mail to relay-fwd on 587 without a login. yarilo's Sieve sender has no login by default, so the pod network of yarilo must be here (or set `fwd.saslUser` and the same password in yarilo). Empty takes `mail.mynetworks`. relay-mx, relay-mta and relay-fwd-out keep `mail.mynetworks` |
| `fwdOut.srsMilter.addr`, `fwdOut.srsMilter.domain` | --- | srs-milter ([yarilomail/srs-milter](https://github.com/yarilomail/srs-milter), mode `both`), e.g. `srs-milter-fwd:8894`, and the SRS domain (arc-milter's `sealDomain`); together or not at all |
| `fwdOut.srsMilter.service.*` | `LoadBalancer`, `externalTrafficPolicy: Local` | Service `relay-fwd-out-srs` for 25, the SRS domain's MX; `loadBalancerIP` is the address its MX record names |
| `fwdOut.enabled` | `false` | Deploy relay-fwd-out; needs `fwd.enabled`, `fwd.tls.secretName`, `fwdOut.saslUser`, `fwdOut.saslSecretName` and `fwdOut.tls.secretName`. `fwd.dkimMilter.addr` beside it refuses to render |
| `fwdOut.saslUser`, `fwdOut.saslSecretName` | --- | relay-fwd's login on relay-fwd-out; the Secret's `password` key is read by both relays |
| `fwdOut.dkimMilter.addr` | --- | relay-fwd-out's signer, e.g. `dkim-milter-fwd:8891` |
| `fwdOut.arcMilter.addr` | --- | relay-fwd-out's ARC sealer, e.g. `arc-milter:8893` ([yarilomail/arc-milter](https://github.com/yarilomail/arc-milter)), added after the DKIM signer (`ARC_MILTER_ADDR`) with `default_action=tempfail`, so its ARC-Message-Signature covers the forwarder's DKIM-Signature and a forward waits in the queue while the sealer is down. arc-milter's own chart opens its port to relay-fwd-out only (`networkPolicy`) |
| `fwdOut.tls.secretName`, `fwdOut.tls.certificate.*` | --- | relay-fwd-out's certificate, as `fwd.tls`; its names must cover `relay-fwd-out.<namespace>.svc.cluster.local` |
| `fwdOut.rateLimit.messagesPerMinute` | `0` | forwarded messages per minute through relay-fwd-out; over it relay-fwd gets 4xx and retries from its queue |
| `fwdOut.service.port` | `587` | relay-fwd-out's port |
| `yarilo.lmtpHost` | — | yarilo-lmtp hostname |
| `yarilo.lmtpPort` | `24` | yarilo-lmtp port |
| `yarilo.saslLoginAddr` | — | yarilo-sasl-login address |
| `db.driver` | `mysql` | The user database of every relay: `mysql` or `pgsql`. Another value refuses to render |
| `mysql.host` | `yarilo-mysql` | Database host, `host` or `host:port`, for both drivers (the name is kept) |
| `mysql.secretName` | — | Secret with the keys `MYSQL_USER`, `MYSQL_PASSWORD` and `MYSQL_DATABASE`, for both drivers (the names are kept) |
| `tls.secretName` | — | TLS secret for STARTTLS. relay-mta and relay-fwd listen on 587 with STARTTLS only, so each needs this or its own `mta.tls.secretName` / `fwd.tls.secretName`; without one the chart refuses to render |
| `tls.certificate.enabled` | `false` | cert-manager writes `tls.secretName` (a `Certificate` of that name) |
| `tls.certificate.issuerRef.name` / `.kind` | — / `ClusterIssuer` | Issuer of that certificate |
| `tls.certificate.dnsNames` / `.renewBefore` | `[]` / `720h` | Names and renewal margin |
| `mta.tls.secretName` | — | relay-mta's own TLS secret in place of `tls.secretName` |
| `mta.tls.certificate.*` | off; `kind: Issuer` | cert-manager writes `mta.tls.secretName`; same fields as `tls.certificate` |
| `mta.tls.issuer.enabled` / `.caSecretName` | `false` / — | Create the CA `Issuer` named by `mta.tls.certificate.issuerRef.name` on that CA secret |
| `fwd.tls.secretName` | — | relay-fwd's own TLS secret in place of `tls.secretName` |
| `fwd.tls.certificate.*` | off; `kind: Issuer` | cert-manager writes `fwd.tls.secretName`; same fields as `tls.certificate`, the Issuer from `mta.tls.issuer` |
| `dkim.secretName` | — | Secret with DKIM private key files |
| `dkim.selector` | `mail` | DKIM selector |
| `dkimMilter.addr` | --- | the DKIM signer as `host:port`, e.g. `dkim-milter:8891` ([yarilomail/dkim-milter](https://github.com/yarilomail/dkim-milter)), added after rspamd to `smtpd_milters` and `non_smtpd_milters` of `relay-mta` and `relay-fwd` (`DKIM_MILTER_ADDR`) with `default_action=tempfail`, so mail waits in the queue while the signer is down; rspamd keeps `milter_default_action = accept`. |
| `mta.mailfromMilter.addr` | --- | mailfrom-milter as `host:port`, e.g. `mailfrom-milter:10031` ([yarilomail/mailfrom-milter](https://github.com/yarilomail/mailfrom-milter)), added to `relay-mta` only (`MAILFROM_MILTER_ADDR`) between rspamd and the signer with `default_action=tempfail`: an authenticated message whose `MAIL FROM` domain is not the login's, or whose `From:` domain is not the `MAIL FROM` domain, is refused before it is signed |
| `fwd.dkimMilter.addr` | --- | `relay-fwd`'s DKIM signer in place of `dkimMilter.addr`, e.g. `dkim-milter-fwd:8891`, the dkim-milter release with `SIGN_DOMAIN` that signs forwarded mail with the forwarder's domain; empty takes `dkimMilter.addr`. |
| `mx.rblRestrictions` | — | Extra Postfix RBL restriction entries |
| `mx.clientAddress.xclientHosts` | `mail.mynetworks` | The clients that may send XCLIENT on `mx.clientAddress.xclientPort` (`smtpd_authorized_xclient_hosts`). With `mail.mynetworks` on loopback only, set the pod network of the clients here |
| `mx.clientAddress.from` | `[]` | With `networkPolicy.enabled`: the pods that dial `mx.clientAddress.xclientPort` and `.proxyPort`, as NetworkPolicy peers; a set port with no peer refuses to render |
| `networkPolicy.enabled` | `false` | One ingress NetworkPolicy per relay pod, see [NetworkPolicy](#networkpolicy) |
| `networkPolicy.submissionFrom` | `[]` | The pods that dial relay-mta:587 (yarilo's Submission and JMAP sending) |
| `networkPolicy.forwardFrom` | `[]` | The pods that dial relay-fwd:587 (yarilo's Sieve redirect and vacation) |

### relay-mta's and relay-fwd's certificates from an internal CA

yarilo dials both by their service names: Submission to relay-mta, the Sieve sender (vacation, redirect, notify) to relay-fwd:587. Each gets its own certificate on those names (`mta.tls`, `fwd.tls`) from one CA `Issuer`, so yarilo verifies both against its internal CA. relay-fwd-out (`fwdOut.tls`) takes its certificate from the same `Issuer`, and relay-fwd verifies it with the `ca.crt` of its own secret. relay-mx keeps `tls.secretName`.

With `mta.tls.issuer` on, the chart creates the CA `Issuer`; the CA's secret it reads is the one thing copied by hand, once, into the release's namespace. For the stand, from yarilo's internal CA:

```sh
kubectl -n yarilo-sb get secret yarilo-internal-ca -o json \
  | jq '{apiVersion, kind, type, data, metadata: {name: "yarilo-internal-ca", namespace: "yarilo-relay"}}' \
  | kubectl apply -f -
```

The copy follows the CA's own lifetime (renewed a year before 2036-07-23); copy it again when the CA is renewed.

### relay-fwd-out's login

relay-fwd logs in to relay-fwd-out with `fwdOut.saslUser` and the `password` key of `fwdOut.saslSecretName`, made once:

```sh
kubectl -n yarilo-relay create secret generic fwd-out-sasl-secret \
  --from-literal=password="$(openssl rand -base64 32 | tr -d '\n')"
```

### NetworkPolicy

With `networkPolicy.enabled` each relay pod gets an ingress policy that opens only the ports something dials:

| Pod | Port | From |
|:---|:---|:---|
| relay-mx | 25 | anywhere |
| relay-mx | `mx.clientAddress.xclientPort`, `.proxyPort` | `mx.clientAddress.from` only: these listeners take the client address from the peer |
| relay-mta | 587 | `networkPolicy.submissionFrom` |
| relay-fwd | 587 | `networkPolicy.forwardFrom` |
| relay-fwd-out | 587 | relay-fwd, by its labels |

relay-mta and relay-fwd have no listener on 25: nothing dials it, and one there would take mail from `mail.mynetworks` without a login. A peer is `{podSelector, namespaceSelector}`; an empty list, or a peer whose `podSelector` is empty, refuses to render, so a slip never opens a port to a whole namespace. The milters and rspamd run in pods of their own that these policies do not select, so their ports are not covered here. Egress is not restricted.

```yaml
networkPolicy:
  enabled: true
  submissionFrom: &yarilo-backend
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: yarilo
      podSelector:
        matchLabels:
          app.kubernetes.io/component: backend
  forwardFrom: *yarilo-backend
```

### DNS records

For a mail domain `example.com` and the forwarding (SRS) domain `fwd.example.com`:

| Name | Type | Value |
|:---|:---|:---|
| `example.com` | MX | the public name of relay-mx, e.g. `10 mx.example.com.` |
| `example.com` | TXT | `v=spf1 ip4:<relay-mta egress IP> -all` |
| `<selector>._domainkey.example.com` | TXT | `v=DKIM1; k=rsa; p=<public key>` of dkim-milter's key for `example.com` |
| `_dmarc.example.com` | TXT | `v=DMARC1; p=quarantine; rua=mailto:dmarc@example.com` |
| `<relay-mta egress IP>` | PTR | the relay's hostname (`mail.hostname`), which resolves back to that IP |

Forwarded mail leaves relay-fwd-out with the sender rewritten to `fwd.example.com` (the SRS domain), so that domain needs records of its own:

| Name | Type | Value |
|:---|:---|:---|
| `fwd.example.com` | TXT | `v=spf1 ip4:<relay-fwd-out egress IP> -all` |
| `<selector>._domainkey.fwd.example.com` | TXT | `v=DKIM1; k=rsa; p=<public key>` of dkim-milter-fwd's key (`d=fwd.example.com`) |
| `fwd.example.com` | MX | a name for relay-fwd-out's own address (`fwdOut.srsMilter.service`), which turns bounces to `SRS0=...@fwd.example.com` back to the sender |
| `<relay-fwd-out egress IP>` | PTR | a name that resolves back to that IP |

### Headers on inbound mail

rspamd's `milter_headers` (`relay-rspamd-config`, `milter_headers.conf`) adds two headers to mail that arrives with no login and not from a local address, which in practice is relay-mx's inbound mail; mail sent with a login through relay-mta or relay-fwd gets neither:

- `Authentication-Results` with the authserv-id `mail.hostname` and the SPF, DKIM and DMARC results of the arrival. An `Authentication-Results` the sender brought with that same authserv-id is removed first (`remove_ar_from`), so a forged `dmarc=pass` never reaches the mailbox or, on a forward, arc-milter, which copies this header into the ARC seal. Headers with other authserv-ids stay.
- `X-Spam-Score`, rspamd's score as a number (`6.30`), which yarilo's Sieve `spamtest` reads (`sieve_spamtest_status_header`). One the sender brought is removed.

rspamd removes a forged `Authentication-Results` only from mail it adds its own to. relay-mta, where every message comes from a login, drops any `Authentication-Results` naming `mail.hostname` with a `header_checks` rule (`/etc/postfix/own-auth-results.regexp`; `nested_header_checks` is empty, so a message attached to it keeps the header the MX wrote), so a user cannot put results in the MX's name into a message that a recipient's redirect then forwards with an ARC seal. relay-fwd has no such rule: a redirected message keeps the MX's header, which arc-milter copies.

`X-Spam: Yes` (the proxy's `spam_header`, from `rspamd.addHeaderScore`) is added as before.

### SRS

SRS lives on relay-fwd-out alone, the one relay that sees exactly the mail it is for: forwards leaving for other domains, and bounces coming back to them. relay-fwd (which also delivers internal redirects) and relay-mx (all inbound mail) never run it. Without relay-fwd-out, forwards leave unrewritten.

One release of srs-milter ([yarilomail/srs-milter](https://github.com/yarilomail/srs-milter)) in mode `both`, set with `fwdOut.srsMilter.addr` and `fwdOut.srsMilter.domain`:

- **Forward**, on 587: the envelope sender of a forward in an active domain of the `domain` table keeps its address, since the relay already passes SPF for it; any other is rewritten into the SRS domain. srs-milter is first in the list: it changes the envelope only, which neither the DKIM signature nor the ARC seal covers, and a forward it cannot decide is tempfailed before anything is signed.
- **Reverse**, on 25: relay-fwd-out is the SRS domain's MX, on an address of its own (Service `relay-fwd-out-srs`). That listener takes the SRS domain itself and nothing else: a regexp access table (`srs-recipients.regexp`) passes only `@<SRS domain>` and refuses every other recipient with 550, `localhost` and the domain's subdomains included; no `permit_mynetworks`, no login. It runs srs-milter alone, which refuses at RCPT every address it does not turn back (not SRS, forged, malformed, expired, over its reply limit) and replaces the rest with the original sender at the end of the message.
- `default_action=tempfail` on both: while srs-milter does not answer, forwards and mail to the SRS domain wait; nothing else passes through it. The domain without the milter, or the milter without the domain, refuses to render and stops relay-fwd-out at start.

### Database secret

The chart reads the keys `MYSQL_USER`, `MYSQL_PASSWORD` and `MYSQL_DATABASE`, for MySQL and PostgreSQL alike; the host is `mysql.host`. Give the password from a file, not on the command line:

```sh
kubectl create secret generic yarilo-postfix-mysql \
  --from-literal=MYSQL_USER=yarilo \
  --from-file=MYSQL_PASSWORD=./db-password \
  --from-literal=MYSQL_DATABASE=yarilo \
  -n yarilo-relay
```

`test/render.sh` (run in CI after `helm lint`) checks which DKIM signer each relay renders with, relay-fwd-out's milter order and its SRS listener on 25, which ports each NetworkPolicy opens to whom, and the database lookup files each relay writes for MySQL and PostgreSQL.

## Release

Bumping `appVersion` in `helm/Chart.yaml` triggers a GitHub Release and pushes a versioned image tag to GHCR.
