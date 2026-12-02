#!/usr/bin/env bash
# Render checks on the chart: which DKIM signer each relay is given, and the
# combinations that must refuse to render.
set -Eeuo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

fails=0
base=(--set fwd.enabled=true --set mta.enabled=true --set mail.domain=example.org --set tls.secretName=relay-tls)

# signer <relay> <helm args...>: DKIM_MILTER_ADDR of that relay's Deployment, or "none".
signer() {
  local relay="$1"; shift
  helm template t helm/ "${base[@]}" "$@" \
    | awk -v d="name: $relay" '$0 ~ "^kind: Deployment" {k=1} k && $0 ~ "^  "d"$" {in_d=1} /^---/ {k=0; in_d=0}
        in_d && /name: DKIM_MILTER_ADDR/ {getline; gsub(/.*value: |"/, ""); print; found=1; exit}
        END {if (!found) print "none"}'
}
# envvar <deployment> <NAME> <helm args...>: that variable's value, or "none".
envvar() {
  local dep="$1" var="$2"; shift 2
  helm template t helm/ "${base[@]}" "$@" \
    | awk -v d="name: $dep" -v v="name: $var" '$0 ~ "^kind: Deployment" {k=1} k && $0 ~ "^  "d"$" {in_d=1} /^---/ {k=0; in_d=0}
        in_d && $0 ~ v"$" {getline; if ($0 ~ /value:/) {gsub(/.*value: |"/, ""); print} else print "secret"; found=1; exit}
        END {if (!found) print "none"}'
}
want() {
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fails=$((fails + 1)); fi
}
refuses() {
  local name="$1" msg="$2"; shift 2
  local out
  if out=$(helm template t helm/ "${base[@]}" "$@" 2>&1); then
    echo "FAIL $name: rendered"; fails=$((fails + 1))
  elif [[ "$out" == *"$msg"* ]]; then echo "ok   $name"
  else echo "FAIL $name: $out"; fails=$((fails + 1)); fi
}

want "no signer: relay-fwd" "$(signer relay-fwd)" none
want "mailfrom-milter off by default" "$(envvar relay-mta MAILFROM_MILTER_ADDR)" none
want "mailfrom-milter on relay-mta" "$(envvar relay-mta MAILFROM_MILTER_ADDR --set mta.mailfromMilter.addr=mailfrom-milter:10031)" mailfrom-milter:10031
want "mailfrom-milter not on relay-fwd" "$(envvar relay-fwd MAILFROM_MILTER_ADDR --set mta.mailfromMilter.addr=mailfrom-milter:10031)" none
want "shared addr: relay-mta" "$(signer relay-mta --set dkimMilter.addr=dkim-milter:8891)" dkim-milter:8891
want "shared addr: relay-fwd" "$(signer relay-fwd --set dkimMilter.addr=dkim-milter:8891)" dkim-milter:8891
want "fwd addr: relay-fwd" "$(signer relay-fwd --set dkimMilter.addr=dkim-milter:8891 --set fwd.dkimMilter.addr=dkim-milter-fwd:8891)" dkim-milter-fwd:8891
want "fwd addr: relay-mta keeps the shared one" "$(signer relay-mta --set dkimMilter.addr=dkim-milter:8891 --set fwd.dkimMilter.addr=dkim-milter-fwd:8891)" dkim-milter:8891
want "fwd addr alone: relay-fwd" "$(signer relay-fwd --set fwd.dkimMilter.addr=dkim-milter-fwd:8891)" dkim-milter-fwd:8891
want "opendkim: relay-fwd" "$(signer relay-fwd --set opendkim.enabled=true)" relay-opendkim:8891
refuses "dkimMilter.addr with opendkim" "dkimMilter.addr and opendkim.enabled both set" \
  --set dkimMilter.addr=dkim-milter:8891 --set opendkim.enabled=true
refuses "fwd.dkimMilter.addr with opendkim" "fwd.dkimMilter.addr and opendkim.enabled both set" \
  --set fwd.dkimMilter.addr=dkim-milter-fwd:8891 --set opendkim.enabled=true

out=(--set fwdOut.enabled=true --set fwdOut.saslUser=fwd_out --set fwdOut.saslSecretName=s
  --set fwdOut.tls.secretName=out-tls --set fwd.tls.secretName=fwd-tls --set fwdOut.srsMilter.addr=srs-milter-fwd:8894
  --set dkimMilter.addr=dkim-milter:8891 --set fwdOut.dkimMilter.addr=dkim-milter-fwd:8891)
want "fwd-out: relay-fwd-out signs" "$(signer relay-fwd-out "${out[@]}")" dkim-milter-fwd:8891
want "fwd-out: relay-fwd does not sign" "$(signer relay-fwd "${out[@]}")" none
want "fwd-out: relay-fwd does not rewrite" "$(envvar relay-fwd SRS_MILTER_ADDR "${out[@]}")" none
want "fwd-out: relay-fwd hands over" "$(envvar relay-fwd FWD_OUT_ADDR "${out[@]}")" relay-fwd-out.default.svc.cluster.local:587
want "fwd-out: relay-fwd-out rewrites" "$(envvar relay-fwd-out SRS_MILTER_ADDR "${out[@]}")" srs-milter-fwd:8894
want "no srs-milter: relay-fwd-out leaves the sender" "$(envvar relay-fwd-out SRS_MILTER_ADDR "${out[@]}" --set fwdOut.srsMilter.addr=)" none
want "fwd-out: relay-mta keeps its signer" "$(signer relay-mta "${out[@]}")" dkim-milter:8891
mxsrs=(--set mx.enabled=true --set mx.srsMilter.addr=srs-milter-mx:8894 --set mx.srsMilter.domain=fwd.example.org)
want "srs-milter: relay-mx accepts the SRS domain" "$(envvar relay-mx SRS_DOMAIN "${mxsrs[@]}")" fwd.example.org
want "srs-milter: relay-mx checks recipients with it" "$(envvar relay-mx SRS_MILTER_ADDR "${mxsrs[@]}")" srs-milter-mx:8894
want "no srs-milter: relay-mx does not accept an SRS domain" "$(envvar relay-mx SRS_DOMAIN --set mx.enabled=true --set mx.srsMilter.domain=fwd.example.org)" none
refuses "relay-mx srs-milter without its domain" "mx.srsMilter.domain is required" --set mx.enabled=true --set mx.srsMilter.addr=srs-milter-mx:8894
want "no fwd-out: relay-fwd rewrites itself" "$(envvar relay-fwd SRS_MILTER_ADDR --set fwd.srsMilter.addr=srs-milter-fwd:8894)" srs-milter-fwd:8894
want "no fwd-out, no srs-milter: relay-fwd leaves the sender" "$(envvar relay-fwd SRS_MILTER_ADDR)" none
refuses "fwd.srsMilter.addr with fwdOut" "relay-fwd-out rewrites, set fwdOut.srsMilter.addr" \
  "${out[@]}" --set fwd.srsMilter.addr=srs-milter-fwd:8894
refuses "fwd.dkimMilter.addr with fwdOut" "relay-fwd-out signs, set fwdOut.dkimMilter.addr" \
  "${out[@]}" --set fwd.dkimMilter.addr=dkim-milter-fwd:8891
refuses "fwdOut without its login" "fwdOut.enabled needs fwdOut.saslUser and fwdOut.saslSecretName" \
  "${out[@]}" --set fwdOut.saslSecretName=
refuses "fwdOut without fwd" "fwdOut.enabled needs fwd.enabled" "${out[@]}" --set fwd.enabled=false
refuses "fwdOut without its TLS secret" "fwdOut.enabled needs fwdOut.tls.secretName" "${out[@]}" --set fwdOut.tls.secretName=
refuses "fwdOut without relay-fwd's CA" "fwdOut.enabled needs fwd.tls.secretName" "${out[@]}" --set fwd.tls.secretName=
refuses "fwdOut.dkimMilter.addr with opendkim" "fwdOut.dkimMilter.addr and opendkim.enabled both set" \
  "${out[@]}" --set dkimMilter.addr= --set opendkim.enabled=true

# NetworkPolicy: which ports each relay pod opens, and to whom.
np=(--set networkPolicy.enabled=true --set mx.enabled=true
  --set-json 'networkPolicy.submissionFrom=[{"podSelector":{"matchLabels":{"c":"backend"}}}]'
  --set-json 'networkPolicy.forwardFrom=[{"podSelector":{"matchLabels":{"c":"backend"}}}]')
# policy <name> <helm args...>: "ports=<p,p> from=<peer labels|any>" per ingress rule, or "none".
policy() {
  local name="$1"; shift
  helm template t helm/ "${base[@]}" "$@" | awk -v d="  name: $name" '
    /^kind: NetworkPolicy/ {k=1} /^---/ {k=0; in_p=0}
    k && $0 == d {in_p=1; next}
    in_p && /^    - / {if (r) out = out r " "; r = ""; from = "any"; ports = ""}
    in_p && /podSelector:/ && !/^  podSelector/ {from = ""}
    in_p && /^              [a-z-]+: / && from != "any" {gsub(/^ +/, ""); from = from $0}
    in_p && /- port:/ {ports = ports (ports ? "," : "") $3}
    in_p && /protocol:/ {r = "ports=" ports " from=" from}
    END {if (r) out = out r; print (out ? out : "none")}'
}
want "netpol off by default" "$(policy relay-mta)" none
want "netpol: relay-mx 25 from anywhere, no fronted port" "$(policy relay-mx "${np[@]}")" "ports=25 from=any"
want "netpol: relay-mx fronted ports from their peers" "$(policy relay-mx "${np[@]}" --set mx.clientAddress.xclientPort=10024 --set mx.clientAddress.proxyPort=10025 --set-json 'mx.clientAddress.from=[{"podSelector":{"matchLabels":{"job-name":"smoketest"}}}]')" "ports=25 from=any ports=10024,10025 from=job-name: smoketest"
refuses "netpol: fronted port with no peer" "mx.clientAddress.from is empty" "${np[@]}" --set mx.clientAddress.xclientPort=10024
want "netpol: relay-mta 587 only" "$(policy relay-mta "${np[@]}")" "ports=587 from=c: backend"
want "netpol: relay-fwd 587 only" "$(policy relay-fwd "${np[@]}")" "ports=587 from=c: backend"
want "netpol: relay-fwd-out 587 from relay-fwd" "$(policy relay-fwd-out "${np[@]}" "${out[@]}")" "ports=587 from=app: relay-fwd"
refuses "netpol: relay-mta with no peer" "networkPolicy.submissionFrom is empty" "${np[@]}" --set-json 'networkPolicy.submissionFrom=[]'
refuses "netpol: empty podSelector" "every peer needs a non-empty podSelector" "${np[@]}" \
  --set-json 'networkPolicy.forwardFrom=[{"namespaceSelector":{"matchLabels":{"n":"y"}},"podSelector":{}}]'

# ports <kind> <name>: the ports a Deployment's containers or a Service expose, comma-joined.
ports() {
  local kind="$1" name="$2"; shift 2
  helm template t helm/ "${base[@]}" "$@" | awk -v k="kind: $kind" -v d="  name: $name" '
    $0 == k {in_k=1} /^---/ {in_k=0; in_d=0}
    in_k && $0 == d {in_d=1}
    in_d && /(containerPort|^      port): / {sub(/.*: /, ""); out = out (out ? "," : "") $0}
    END {print (out ? out : "none")}'
}
want "relay-mta Deployment: no 25" "$(ports Deployment relay-mta)" 587
want "relay-mta Service: no 25" "$(ports Service relay-mta)" 587
want "relay-fwd Deployment: no 25" "$(ports Deployment relay-fwd)" 587
want "relay-fwd Service: no 25" "$(ports Service relay-fwd)" 587
want "relay-mx keeps 25" "$(ports Service relay-mx --set mx.enabled=true)" 25
refuses "relay-mta without TLS" "mta.enabled needs mta.tls.secretName or tls.secretName" --set tls.secretName= --set fwd.enabled=false
refuses "relay-fwd without TLS" "fwd.enabled needs fwd.tls.secretName or tls.secretName" --set tls.secretName= --set mta.enabled=false

# arc-milter: on relay-fwd-out only, after the DKIM signer.
want "arc-milter off by default" "$(envvar relay-fwd-out ARC_MILTER_ADDR "${out[@]}")" none
want "arc-milter on relay-fwd-out" "$(envvar relay-fwd-out ARC_MILTER_ADDR "${out[@]}" --set fwdOut.arcMilter.addr=arc-milter:8893)" arc-milter:8893
want "arc-milter not on relay-fwd" "$(envvar relay-fwd ARC_MILTER_ADDR "${out[@]}" --set fwdOut.arcMilter.addr=arc-milter:8893)" none
want "arc-milter not on relay-mta" "$(envvar relay-mta ARC_MILTER_ADDR "${out[@]}" --set fwdOut.arcMilter.addr=arc-milter:8893)" none

# relay-fwd-out's milter list: the signer, then the sealer; each alone as well.
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fwdout_milters() {
  ( postconf() { case "$2" in smtpd_milters\ =*) echo "${2#smtpd_milters = }" ;; esac; }
    _gen_mysql_cf() { :; }; _sasldb_user() { :; }
    sed -n '/^_milters=""/,/^postconf -e "smtpd_milters/p' docker/postfix/scripts/configure-fwd-out.sh > "$tmp/m.sh"
    DKIM_MILTER_ADDR="$1" ARC_MILTER_ADDR="$2" SRS_MILTER_ADDR="${3:-}"; . "$tmp/m.sh" )
}
# mx_srs <SRS_DOMAIN> <SRS_MILTER_ADDR>: relay_domains and smtpd_milters
# relay-mx sets, or the FATAL line.
mx_srs() {
  ( postconf() { case "$2" in relay_domains\ =*|smtpd_milters\ =*) printf '%s|' "$2" ;; esac; }
    RSPAMD_ADDR=relay-rspamd:11332 SRS_DOMAIN="$1" SRS_MILTER_ADDR="$2"
    sed -n '/^if \[ -n "${SRS_DOMAIN}" \] ||/,/^fi$/p; /^_milters=/,/^postconf -e "smtpd_milters/p' docker/postfix/scripts/configure-mx.sh > "$tmp/mx.sh"
    . "$tmp/mx.sh" 2>&1 )
}
want "milters: signer then sealer" "$(fwdout_milters dkim-milter-fwd:8891 arc-milter:8893)" \
  "{ inet:dkim-milter-fwd:8891, default_action=tempfail }, { inet:arc-milter:8893, default_action=tempfail }"
want "milters: signer alone" "$(fwdout_milters dkim-milter-fwd:8891 "")" "{ inet:dkim-milter-fwd:8891, default_action=tempfail }"
want "milters: sealer alone" "$(fwdout_milters "" arc-milter:8893)" "{ inet:arc-milter:8893, default_action=tempfail }"
want "milters: SRS, signer, sealer" "$(fwdout_milters dkim-milter-fwd:8891 arc-milter:8893 srs-milter-fwd:8894)" \
  "{ inet:srs-milter-fwd:8894, default_action=tempfail }, { inet:dkim-milter-fwd:8891, default_action=tempfail }, { inet:arc-milter:8893, default_action=tempfail }"
want "milters: SRS alone" "$(fwdout_milters "" "" srs-milter-fwd:8894)" "{ inet:srs-milter-fwd:8894, default_action=tempfail }"
want "relay-mx: SRS domain, srs-milter before rspamd" "$(mx_srs fwd.example.org srs-milter-mx:8894)" \
  "relay_domains = fwd.example.org|smtpd_milters = { inet:srs-milter-mx:8894, default_action=tempfail }, inet:relay-rspamd:11332|"
want "relay-mx: no SRS" "$(mx_srs "" "")" "smtpd_milters = inet:relay-rspamd:11332|"
want "relay-mx: SRS domain without the milter" "$(mx_srs fwd.example.org "")" "FATAL: SRS_DOMAIN and SRS_MILTER_ADDR go together"
want "relay-mx: the milter without the domain" "$(mx_srs "" srs-milter-mx:8894)" "FATAL: SRS_DOMAIN and SRS_MILTER_ADDR go together"

# relay-mta drops an Authentication-Results in the MX's name; relay-fwd keeps
# the MX's, which arc-milter copies. Postfix regexp tables are ERE, matched
# without case.
ar_rule=$(sh docker/postfix/scripts/own-ar-regexp.sh mail.example.org)
ar_drops() { printf '%s\n' "$1" | grep -Eiq "$(printf '%s' "$ar_rule" | sed 's|^/||; s|/ IGNORE$||')" && echo dropped || echo kept; }
want "own AR dropped" "$(ar_drops 'Authentication-Results: mail.example.org; spf=pass')" dropped
want "own AR dropped, any case" "$(ar_drops 'authentication-results:MAIL.example.org;dkim=pass')" dropped
want "own AR dropped, version after the id" "$(ar_drops 'Authentication-Results: mail.example.org 1; none')" dropped
want "foreign AR kept" "$(ar_drops 'Authentication-Results: mx.other.example; spf=pass')" kept
want "a longer name kept" "$(ar_drops 'Authentication-Results: mail.example.org.evil; spf=pass')" kept
want "dot is not a wildcard" "$(ar_drops 'Authentication-Results: mailXexample.org; spf=pass')" kept
want "relay-mta sets the rule" "$(grep -c 'own-ar-regexp.sh "${MAIL_HOSTNAME}"' docker/postfix/scripts/configure-mta.sh)" 1
# nested_header_checks defaults to header_checks: an attached message keeps its header.
want "relay-mta: not in attached messages" "$(grep -cx 'postconf -e "nested_header_checks ="' docker/postfix/scripts/configure-mta.sh)" 1
want "relay-fwd does not" "$(grep -c 'own-ar-regexp' docker/postfix/scripts/configure-fwd.sh docker/postfix/scripts/configure-fwd-out.sh | awk -F: '{s+=$2} END {print s}')" 0

[ "$fails" -eq 0 ] || { echo "$fails render check(s) failed"; exit 1; }
