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

out=(--set fwdOut.enabled=true --set fwdOut.saslUser=fwd_out --set fwdOut.saslSecretName=s
  --set fwdOut.tls.secretName=out-tls --set fwd.tls.secretName=fwd-tls --set fwdOut.srsMilter.addr=srs-milter-fwd:8894
  --set fwdOut.srsMilter.domain=fwd.example.org
  --set dkimMilter.addr=dkim-milter:8891 --set fwdOut.dkimMilter.addr=dkim-milter-fwd:8891)
want "fwd-out: relay-fwd-out signs" "$(signer relay-fwd-out "${out[@]}")" dkim-milter-fwd:8891
want "fwd-out: relay-fwd does not sign" "$(signer relay-fwd "${out[@]}")" none
want "fwd-out: relay-fwd does not rewrite" "$(envvar relay-fwd SRS_MILTER_ADDR "${out[@]}")" none
want "fwd-out: relay-fwd hands over" "$(envvar relay-fwd FWD_OUT_ADDR "${out[@]}")" relay-fwd-out.default.svc.cluster.local:587
want "fwd-out: relay-fwd-out rewrites" "$(envvar relay-fwd-out SRS_MILTER_ADDR "${out[@]}")" srs-milter-fwd:8894
want "fwd-out: relay-fwd-out knows the SRS domain" "$(envvar relay-fwd-out SRS_DOMAIN "${out[@]}")" fwd.example.org
want "no srs-milter: relay-fwd-out leaves the sender" "$(envvar relay-fwd-out SRS_MILTER_ADDR "${out[@]}" --set fwdOut.srsMilter.addr= --set fwdOut.srsMilter.domain=)" none
refuses "srs-milter without the SRS domain" "fwdOut.srsMilter.addr and fwdOut.srsMilter.domain go together" "${out[@]}" --set fwdOut.srsMilter.domain=
refuses "SRS domain without srs-milter" "fwdOut.srsMilter.addr and fwdOut.srsMilter.domain go together" "${out[@]}" --set fwdOut.srsMilter.addr=
want "fwd-out: relay-mta keeps its signer" "$(signer relay-mta "${out[@]}")" dkim-milter:8891
want "SRS on relay-fwd-out alone: relay-mx" "$(helm template t helm/ "${base[@]}" "${out[@]}" --set mx.enabled=true | grep -c 'SRS_')" 2
# The SRS domain's MX: its own Service on 25, on the address given.
srs_svc() { helm template t helm/ "${base[@]}" "${out[@]}" "$@" | awk '/^kind: Service/ {k=1} /^---/ {k=0; s=0} k && /^  name: relay-fwd-out-srs$/ {s=1} s && /(type|loadBalancerIP|externalTrafficPolicy|port):/ {gsub(/^ +/, ""); printf "%s ", $0}'; }
want "SRS MX Service" "$(srs_svc --set fwdOut.srsMilter.service.loadBalancerIP=192.0.2.25)" \
  "type: LoadBalancer loadBalancerIP: 192.0.2.25 externalTrafficPolicy: Local port: 25 "
want "no SRS domain: no 25 Service" "$(srs_svc --set fwdOut.srsMilter.addr= --set fwdOut.srsMilter.domain=)" ""
refuses "fwd.dkimMilter.addr with fwdOut" "relay-fwd-out signs, set fwdOut.dkimMilter.addr" \
  "${out[@]}" --set fwd.dkimMilter.addr=dkim-milter-fwd:8891
refuses "fwdOut without its login" "fwdOut.enabled needs fwdOut.saslUser and fwdOut.saslSecretName" \
  "${out[@]}" --set fwdOut.saslSecretName=
refuses "fwdOut without fwd" "fwdOut.enabled needs fwd.enabled" "${out[@]}" --set fwd.enabled=false
refuses "fwdOut without its TLS secret" "fwdOut.enabled needs fwdOut.tls.secretName" "${out[@]}" --set fwdOut.tls.secretName=
refuses "fwdOut without relay-fwd's CA" "fwdOut.enabled needs fwd.tls.secretName" "${out[@]}" --set fwd.tls.secretName=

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
want "netpol: relay-fwd-out 587 from relay-fwd, 25 from anywhere" "$(policy relay-fwd-out "${np[@]}" "${out[@]}")" "ports=587 from=app: relay-fwd ports=25 from=any"
want "netpol: relay-fwd-out without SRS, 587 alone" "$(policy relay-fwd-out "${np[@]}" "${out[@]}" --set fwdOut.srsMilter.addr= --set fwdOut.srsMilter.domain=)" "ports=587 from=app: relay-fwd"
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
    _gen_db_cf() { :; }; _sasldb_user() { :; }
    sed -n '/^_milters=""/,/^postconf -e "smtpd_milters/p' docker/postfix/scripts/configure-fwd-out.sh > "$tmp/m.sh"
    DKIM_MILTER_ADDR="$1" ARC_MILTER_ADDR="$2" SRS_MILTER_ADDR="${3:-}"; . "$tmp/m.sh" )
}
# fwdout_srs <SRS_DOMAIN> <SRS_MILTER_ADDR>: relay_domains and the 25 listener
# relay-fwd-out writes, or the FATAL line.
fwdout_srs() {
  ( postconf() { case "$2" in relay_domains\ =*) printf '%s|' "$2" ;; esac; }
    SRS_DOMAIN="$1" SRS_MILTER_ADDR="$2"; : > "$tmp/master.cf"
    sed -n '/^if \[ -n "${SRS_DOMAIN}" \] ||/,/^fi$/p; /^if \[ -n "${SRS_DOMAIN}" \]; then/,/^fi$/p' docker/postfix/scripts/configure-fwd-out.sh \
      | sed "s|/etc/postfix/master.cf|$tmp/master.cf|; s|/etc/postfix/srs-recipients.regexp|$tmp/srs-recipients.regexp|" > "$tmp/srs.sh"
    . "$tmp/srs.sh" 2>&1; tr -s ' \n' ' ' < "$tmp/master.cf" )
}
want "milters: signer then sealer" "$(fwdout_milters dkim-milter-fwd:8891 arc-milter:8893)" \
  "{ inet:dkim-milter-fwd:8891, default_action=tempfail }, { inet:arc-milter:8893, default_action=tempfail }"
want "milters: signer alone" "$(fwdout_milters dkim-milter-fwd:8891 "")" "{ inet:dkim-milter-fwd:8891, default_action=tempfail }"
want "milters: sealer alone" "$(fwdout_milters "" arc-milter:8893)" "{ inet:arc-milter:8893, default_action=tempfail }"
want "milters: SRS, signer, sealer" "$(fwdout_milters dkim-milter-fwd:8891 arc-milter:8893 srs-milter-fwd:8894)" \
  "{ inet:srs-milter-fwd:8894, default_action=tempfail }, { inet:dkim-milter-fwd:8891, default_action=tempfail }, { inet:arc-milter:8893, default_action=tempfail }"
want "milters: SRS alone" "$(fwdout_milters "" "" srs-milter-fwd:8894)" "{ inet:srs-milter-fwd:8894, default_action=tempfail }"
srs25=$(fwdout_srs fwd.example.org srs-milter-fwd:8894)
want "SRS: relay domain" "${srs25%%|*}" "relay_domains = fwd.example.org"
want "SRS: 25 listens" "$(echo "$srs25" | grep -c 'smtp inet n - n - - smtpd')" 1
want "SRS: 25 has no login" "$(echo "$srs25" | grep -c 'smtpd_sasl_auth_enable=no')" 1
want "SRS: 25 relays only its domain, no mynetworks" "$(echo "$srs25" | grep -o 'smtpd_relay_restrictions=[^ ]*')" "smtpd_relay_restrictions=reject_unauth_destination"
want "SRS: 25 runs srs-milter alone" "$(echo "$srs25" | grep -o 'smtpd_milters=[^ ]*')" "smtpd_milters={inet:srs-milter-fwd:8894,default_action=tempfail}"
want "SRS: 25 refuses what the regexp does not take" "$(echo "$srs25" | grep -o 'smtpd_recipient_restrictions=[^ ]*')" \
  "smtpd_recipient_restrictions=reject_non_fqdn_recipient,reject_unauth_destination,check_recipient_access,regexp:$tmp/srs-recipients.regexp,reject"
# srs_rcpt <address>: the action the 25 listener's regexp gives it, first match
# wins as in Postfix (matched without case, as Postfix regexp tables are).
srs_rcpt() {
  local re act
  while read -r re act; do
    re=${re#/}; re=${re%/}
    if printf '%s\n' "$1" | grep -Eiq "$re"; then echo "${act%% *}"; return; fi
  done < "$tmp/srs-recipients.regexp"
  echo none
}
want "SRS: 25 takes the SRS domain" "$(srs_rcpt SRS0=ab=CD=ext.test=x@fwd.example.org)" OK
want "SRS: 25 takes it in any case" "$(srs_rcpt SRS0=ab=CD=ext.test=x@FWD.Example.ORG)" OK
want "SRS: 25 refuses localhost" "$(srs_rcpt root@localhost)" 550
want "SRS: 25 refuses a subdomain" "$(srs_rcpt x@sub.fwd.example.org)" 550
want "SRS: 25 refuses a longer name" "$(srs_rcpt x@fwd.example.org.evil)" 550
want "SRS: dot is not a wildcard" "$(srs_rcpt x@fwdXexample.org)" 550
want "SRS: 25 refuses the relay's own domain" "$(srs_rcpt postmaster@example.org)" 550
want "no SRS: no 25" "$(fwdout_srs "" "")" ""
want "SRS domain without the milter" "$(fwdout_srs fwd.example.org "")" "FATAL: SRS_DOMAIN and SRS_MILTER_ADDR go together"
want "the milter without the domain" "$(fwdout_srs "" srs-milter-fwd:8894)" "FATAL: SRS_DOMAIN and SRS_MILTER_ADDR go together"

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

# policyd: env only when its address is set, and the hook lines the scripts write.
want "policyd: relay-mta off by default" "$(envvar relay-mta POLICYD_ADDR)" none
want "policyd: relay-mx off by default" "$(envvar relay-mx POLICYD_ADDR --set mx.enabled=true)" none
want "policyd: relay-mta address" "$(envvar relay-mta POLICYD_ADDR --set mta.policyd.addr=policyd:12341)" policyd:12341
want "policyd: relay-mx address" "$(envvar relay-mx POLICYD_ADDR --set mx.enabled=true --set mx.policyd.addr=policyd:12341)" policyd:12341
want "policyd: relay-mta address does not reach relay-mx" "$(envvar relay-mx POLICYD_ADDR --set mx.enabled=true --set mta.policyd.addr=policyd:12341)" none
want "policyd: relay-mx address does not reach relay-mta" "$(envvar relay-mta POLICYD_ADDR --set mx.enabled=true --set mx.policyd.addr=policyd:12341)" none
want "policyd: not on relay-fwd" "$(envvar relay-fwd POLICYD_ADDR --set mta.policyd.addr=policyd:12341 --set mx.policyd.addr=policyd:12341)" none
# mta_policyd <POLICYD_ADDR>: the restriction lines relay-mta writes, "|"-joined.
mta_policyd() {
  ( postconf() { printf '%s|' "$2"; }
    sed -n '/^if \[ -n "${POLICYD_ADDR}" \]; then/,/^fi$/p' docker/postfix/scripts/configure-mta.sh > "$tmp/p.sh"
    POLICYD_ADDR="$1"; . "$tmp/p.sh" )
}
# mx_rcpt <POLICYD_ADDR> <RBL_RESTRICTIONS>: relay-mx's smtpd_recipient_restrictions.
mx_rcpt() {
  ( postconf() { case "$2" in smtpd_recipient_restrictions\ =*) echo "${2#smtpd_recipient_restrictions = }" ;; esac; }
    sed -n '/^RCPT_RESTRICTIONS=/,/^postconf -e "smtpd_recipient_restrictions/p' docker/postfix/scripts/configure-mx.sh > "$tmp/r.sh"
    POLICYD_ADDR="$1" RBL_RESTRICTIONS="$2"; . "$tmp/r.sh" )
}
hook_send="check_policy_service { inet:policyd:12341, timeout=10s, default_action=DUNNO, policy_context=send }"
want "policyd: relay-mta writes nothing without an address" "$(mta_policyd "")" ""
want "policyd: relay-mta on RCPT and at the end of the message" "$(mta_policyd policyd:12341)" \
  "smtpd_recipient_restrictions = ${hook_send}|smtpd_end_of_data_restrictions = ${hook_send}|"
want "policyd: relay-mx without an address" "$(mx_rcpt "" "reject_rbl_client rbl.test")" \
  "permit_mynetworks, reject_non_fqdn_recipient, reject_unknown_recipient_domain, reject_unauth_destination, reject_rbl_client rbl.test"
want "policyd: relay-mx last, after the RBL and reject_unlisted_recipient" "$(mx_rcpt policyd:12341 "reject_rbl_client rbl.test")" \
  "permit_mynetworks, reject_non_fqdn_recipient, reject_unknown_recipient_domain, reject_unauth_destination, reject_rbl_client rbl.test, reject_unlisted_recipient, check_policy_service { inet:policyd:12341, timeout=10s, default_action=DUNNO, policy_context=receive }"
want "policyd: relay-mx without RBL" "$(mx_rcpt policyd:12341 "")" \
  "permit_mynetworks, reject_non_fqdn_recipient, reject_unknown_recipient_domain, reject_unauth_destination, reject_unlisted_recipient, check_policy_service { inet:policyd:12341, timeout=10s, default_action=DUNNO, policy_context=receive }"

# mynetworks: loopback only by default and on the stand; the stand names the
# pod network for XCLIENT on 10024 instead.
sb=(-f helm_values/values-sandbox.yaml)
want "mynetworks: chart default is loopback only" "$(envvar relay-mx MAIL_MYNETWORKS --set mx.enabled=true)" 127.0.0.0/8
want "mynetworks: script default is loopback only" "$(sed -n 's/^MAIL_MYNETWORKS="${MAIL_MYNETWORKS:-\(.*\)}"$/\1/p' docker/postfix/scripts/common.sh)" 127.0.0.0/8
want "mynetworks: stand relay-mx has no 10. network" "$(envvar relay-mx MAIL_MYNETWORKS "${sb[@]}" | grep -c '10\.' || true)" 0
want "mynetworks: stand relay-mx is loopback only" "$(envvar relay-mx MAIL_MYNETWORKS "${sb[@]}")" 127.0.0.0/8
want "xclient: stand relay-mx hosts" "$(envvar relay-mx MX_XCLIENT_HOSTS "${sb[@]}")" 10.1.0.0/16
want "xclient: no hosts set, no variable" "$(envvar relay-mx MX_XCLIENT_HOSTS --set mx.enabled=true --set mx.clientAddress.xclientPort=10024)" none
# mx_xclient <MX_XCLIENT_PORT> <MX_XCLIENT_HOSTS>: the master.cf entry relay-mx writes for that port.
mx_xclient() {
  ( postconf() { [ "$1" = -M ] && echo "$2"; }
    sed -n '/^if \[ -n "${MX_XCLIENT_PORT:-}" \]; then/,/^fi$/p' docker/postfix/scripts/configure-mx.sh > "$tmp/x.sh"
    MX_XCLIENT_PORT="$1" MX_XCLIENT_HOSTS="$2"; . "$tmp/x.sh" )
}
want "xclient: 10024 trusts the stand pod network" "$(mx_xclient 10024 "$(envvar relay-mx MX_XCLIENT_HOSTS "${sb[@]}")")" \
  '10024/inet=10024 inet n - n - - smtpd -o smtpd_authorized_xclient_hosts=10.1.0.0/16'
want "xclient: no hosts falls back to mynetworks" "$(mx_xclient 10024 "")" \
  '10024/inet=10024 inet n - n - - smtpd -o smtpd_authorized_xclient_hosts=$mynetworks'

# relay-fwd alone has trusted networks of its own: on the stand the pod
# network, from which yarilo's Sieve sender hands over mail without a login.
want "fwd mynetworks: stand relay-fwd trusts loopback and the pod network" "$(envvar relay-fwd MAIL_MYNETWORKS "${sb[@]}")" "127.0.0.0/8 10.1.0.0/16"
want "fwd mynetworks: chart default is loopback and 10.0.0.0/8" "$(envvar relay-fwd MAIL_MYNETWORKS)" "127.0.0.0/8 10.0.0.0/8"
want "fwd mynetworks: chart default relay-mx stays loopback" "$(envvar relay-mx MAIL_MYNETWORKS --set mx.enabled=true)" 127.0.0.0/8
want "fwd mynetworks: empty takes mail.mynetworks" "$(envvar relay-fwd MAIL_MYNETWORKS --set fwd.mynetworks= --set mail.mynetworks=192.0.2.0/24)" 192.0.2.0/24
for r in relay-mx relay-mta relay-fwd-out; do
  want "fwd mynetworks: stand $r keeps loopback" "$(envvar $r MAIL_MYNETWORKS "${sb[@]}")" 127.0.0.0/8
done

# fwd_submission <SASL_USER>: the submission entry relay-fwd writes to master.cf.
fwd_submission() {
  ( postconf() { :; }; _sasldb_user() { :; }
    sed -n '/^if \[ -f "\/run\/postfix\/tls\/tls.crt" \]; then/,/^fi$/p' docker/postfix/scripts/configure-fwd.sh \
      | sed -e 's|^if \[ -f "/run/postfix/tls/tls.crt" \]; then|if true; then|' -e "s|/etc/postfix/master.cf|$tmp/fwd-master.cf|" > "$tmp/f.sh"
    : > "$tmp/fwd-master.cf"
    SASL_USER="$1" SASL_PASSWORD="${1:+p}"; . "$tmp/f.sh"
    cat "$tmp/fwd-master.cf" )
}
want "fwd 587 with a login: the recipient list lets the login through" \
  "$(fwd_submission sieve_relay | grep -o 'smtpd_recipient_restrictions=[^ ]*')" \
  "smtpd_recipient_restrictions=permit_mynetworks,permit_sasl_authenticated,reject_unauth_destination"
want "fwd 587 with a login: the relay list lets the login through" \
  "$(fwd_submission sieve_relay | grep -o 'smtpd_relay_restrictions=[^ ]*')" \
  "smtpd_relay_restrictions=permit_mynetworks,permit_sasl_authenticated,reject"
want "fwd 587 without a login: mynetworks only" \
  "$(fwd_submission "" | grep -o 'smtpd_relay_restrictions=[^ ]*')" "smtpd_relay_restrictions=permit_mynetworks,reject"

# The user database: db.driver reaches every relay that reads it.
for r in relay-mx relay-mta relay-fwd; do
  want "db.driver: $r is mysql by default" "$(envvar $r DB_DRIVER --set mx.enabled=true)" mysql
  want "db.driver: $r takes pgsql" "$(envvar $r DB_DRIVER --set mx.enabled=true --set db.driver=pgsql)" pgsql
done
want "db.driver: the stand is mysql" "$(envvar relay-mx DB_DRIVER "${sb[@]}")" mysql
want "db.driver: mysql.host keeps its name" "$(envvar relay-mx MYSQL_HOST --set mx.enabled=true --set db.driver=pgsql --set mysql.host=pg.db:5432)" pg.db:5432
want "db.driver: the Secret keys keep their names" \
  "$(helm template t helm/ "${base[@]}" --set mysql.secretName=s --set db.driver=pgsql | grep -oE 'key: MYSQL_[A-Z]+' | sort -u | tr '\n' ' ')" \
  "key: MYSQL_DATABASE key: MYSQL_PASSWORD key: MYSQL_USER "
refuses "db.driver: an unknown driver refuses to render" 'db.driver "oracle": want mysql or pgsql' --set db.driver=oracle

# db_files <driver>: the lookup files common.sh and configure-mta.sh write,
# one "name|content" line each, the newlines of a file as " ; ".
db_files() {
  ( postconf() { :; }; chmod() { :; }
    d="$tmp/db-$1"; rm -rf "$d"; mkdir -p "$d"
    { sed -n '/^# The user database: DB_DRIVER/,/^    "SELECT username FROM mailbox WHERE username=.%s. AND active=.1."$/p' docker/postfix/scripts/common.sh
      sed -n '/^_gen_db_cf sender-login/,/active=.1."$/p' docker/postfix/scripts/configure-mta.sh
    } | sed "s|/etc/postfix/|$d/|g" > "$tmp/db.sh"
    DB_DRIVER="$1" MYSQL_HOST="db.test:5432" MYSQL_USER="u" MYSQL_PASSWORD="p@ss:w/rd%1 x" MYSQL_DBNAME="mail"
    . "$tmp/db.sh"
    for f in "$d"/*.cf; do printf '%s|%s\n' "$(basename "$f")" "$(awk 'NR > 1 {printf " ; "} {printf "%s", $0}' "$f")"; done )
}
q_domains="SELECT domain FROM domain WHERE domain='%s' AND active='1'"
q_aliases="SELECT goto FROM alias WHERE address='%s' AND active='1' UNION ALL SELECT username FROM mailbox WHERE username='%s' AND active='1' AND NOT EXISTS (SELECT 1 FROM alias WHERE address='%s' AND active='1') UNION ALL SELECT goto FROM alias WHERE address='@%d' AND active='1' AND NOT EXISTS (SELECT 1 FROM alias WHERE address='%s' AND active='1') AND NOT EXISTS (SELECT 1 FROM mailbox WHERE username='%s' AND active='1')"
q_mailbox="SELECT username FROM mailbox WHERE username='%s' AND active='1'"
q_sender="SELECT username FROM mailbox WHERE username='%u@%d' AND active='1' UNION ALL SELECT goto FROM alias WHERE address='%u@%d' AND active='1'"
mysql_files=$(db_files mysql)
pgsql_files=$(db_files pgsql)
my="hosts = db.test:5432 ; user = u ; password = p@ss:w/rd%1 x ; dbname = mail"
pg="hosts = postgresql://u:p%40ss%3Aw%2Frd%251%20x@db.test:5432/mail?sslmode=prefer"
for n in domains aliases mailbox sender-login; do
  case $n in domains) q=$q_domains ;; aliases) q=$q_aliases ;; mailbox) q=$q_mailbox ;; sender-login) q=$q_sender ;; esac
  want "db file mysql-$n.cf" "$(printf '%s\n' "$mysql_files" | grep "^mysql-$n.cf|")" "mysql-$n.cf|$my ; query = $q ; tls_verify_cert = no"
  want "db file pgsql-$n.cf" "$(printf '%s\n' "$pgsql_files" | grep "^pgsql-$n.cf|")" "pgsql-$n.cf|$pg ; query = $q"
done
want "db files: four for mysql, no other" "$(printf '%s\n' "$mysql_files" | cut -d'|' -f1 | tr '\n' ' ')" "mysql-aliases.cf mysql-domains.cf mysql-mailbox.cf mysql-sender-login.cf "
want "db files: four for pgsql, no other" "$(printf '%s\n' "$pgsql_files" | cut -d'|' -f1 | tr '\n' ' ')" "pgsql-aliases.cf pgsql-domains.cf pgsql-mailbox.cf pgsql-sender-login.cf "
want "db: every query has active='1' and none active=1" \
  "$(grep -hv '^ *#' docker/postfix/scripts/common.sh docker/postfix/scripts/configure-mta.sh | grep -oE "active ?= ?'?1'?" | sort | uniq -c | tr -s ' ' | tr '\n' ' ')" " 10 active='1' "

# db_maps <relay script> <driver>: the lookup tables that relay names.
db_maps() {
  ( postconf() { case "$2" in virtual_*|smtpd_sender_login_maps*) printf '%s|' "$2" ;; esac; }
    DB_DRIVER="$2"; eval "$(sed -n '/^_db_map()/p' docker/postfix/scripts/common.sh)"
    grep -E '^ *postconf -e "(virtual_(mailbox_domains|alias_maps|mailbox_maps)|smtpd_sender_login_maps) = \$\(_db_map' "docker/postfix/scripts/$1" \
      | sed 's/^ *//' > "$tmp/maps.sh"
    . "$tmp/maps.sh" )
}
want "db maps: relay-mx on pgsql" "$(db_maps configure-mx.sh pgsql)" \
  "virtual_mailbox_domains = pgsql:/etc/postfix/pgsql-domains.cf|virtual_alias_maps = pgsql:/etc/postfix/pgsql-aliases.cf|virtual_mailbox_maps = pgsql:/etc/postfix/pgsql-mailbox.cf|"
want "db maps: relay-mta on pgsql" "$(db_maps configure-mta.sh pgsql)" \
  "virtual_mailbox_domains = pgsql:/etc/postfix/pgsql-domains.cf|virtual_alias_maps = pgsql:/etc/postfix/pgsql-aliases.cf|smtpd_sender_login_maps = pgsql:/etc/postfix/pgsql-sender-login.cf|"
want "db maps: relay-fwd on pgsql" "$(db_maps configure-fwd.sh pgsql)" "virtual_mailbox_domains = pgsql:/etc/postfix/pgsql-domains.cf|"
want "db maps: relay-mx on mysql, the names of before" "$(db_maps configure-mx.sh mysql)" \
  "virtual_mailbox_domains = mysql:/etc/postfix/mysql-domains.cf|virtual_alias_maps = mysql:/etc/postfix/mysql-aliases.cf|virtual_mailbox_maps = mysql:/etc/postfix/mysql-mailbox.cf|"
want "db maps: no mysql: left in the scripts" "$(grep -c 'mysql:/etc' docker/postfix/scripts/*.sh | awk -F: '{s+=$2} END {print s}')" 0
want "db: the image has both drivers" "$(grep -cE '^ +postfix-(mysql|pgsql) ' docker/postfix/Dockerfile)" 2

[ "$fails" -eq 0 ] || { echo "$fails render check(s) failed"; exit 1; }
