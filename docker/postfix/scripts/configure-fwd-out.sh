#!/bin/sh
# relay-fwd-out: yarilo's mail for other domains, from relay-fwd only on 587.
# Rewrites the envelope sender with SRS (srs-milter), signs it
# (dkim-milter-fwd), seals it (arc-milter), then delivers. With an SRS domain
# it is also that domain's MX on 25: a bounce to an SRS address is turned back
# to the original sender by the same srs-milter.
set -eu
. /common.sh

DKIM_MILTER_ADDR="${DKIM_MILTER_ADDR:-}"
ARC_MILTER_ADDR="${ARC_MILTER_ADDR:-}"
SRS_MILTER_ADDR="${SRS_MILTER_ADDR:-}"
SRS_DOMAIN="${SRS_DOMAIN:-}"
SASL_USER="${SASL_USER:?SASL_USER: the account relay-fwd logs in with}"
SASL_PASSWORD="${SASL_PASSWORD:?SASL_PASSWORD is required}"
RATE_LIMIT="${RATE_LIMIT:-0}"

[ -f /run/postfix/tls/tls.crt ] || { echo "FATAL: relay-fwd-out needs its TLS secret" >&2; exit 1; }

postconf -e "relayhost ="

# The SRS domain and its milter go together: the domain without the milter
# would accept any address in it on 25.
if [ -n "${SRS_DOMAIN}" ] || [ -n "${SRS_MILTER_ADDR}" ]; then
    [ -n "${SRS_DOMAIN}" ] && [ -n "${SRS_MILTER_ADDR}" ] \
        || { echo "FATAL: SRS_DOMAIN and SRS_MILTER_ADDR go together" >&2; exit 1; }
    postconf -e "relay_domains = ${SRS_DOMAIN}"
    # 25 takes the SRS domain itself and nothing else: reject_unauth_destination
    # alone would also pass mydestination (localhost) and the SRS domain's
    # subdomains. A literal match on the domain, every other recipient refused.
    _srs_re=$(printf '%s' "${SRS_DOMAIN}" | sed 's/[.]/\\./g')
    printf '/@%s$/ OK\n/./ 550 5.1.1 Recipient address rejected: only %s is served here\n' \
        "${_srs_re}" "${SRS_DOMAIN}" > /etc/postfix/srs-recipients.regexp
fi

# srs-milter first: it changes the envelope sender only, which neither the
# DKIM signature nor the ARC seal covers, so its place does not touch them;
# first, a forward it cannot rewrite is tempfailed before anything is signed.
# Then the ARC sealer after the DKIM signer, so its AMS covers the
# DKIM-Signature. All tempfail, so a forward waits in the queue rather than
# leave unsigned or with a sender that fails SPF.
_milters=""
if [ -n "${SRS_MILTER_ADDR}" ]; then
    _milters="{ inet:${SRS_MILTER_ADDR}, default_action=tempfail }"
fi
if [ -n "${DKIM_MILTER_ADDR}" ]; then
    _milters="${_milters:+${_milters}, }{ inet:${DKIM_MILTER_ADDR}, default_action=tempfail }"
fi
if [ -n "${ARC_MILTER_ADDR}" ]; then
    _milters="${_milters:+${_milters}, }{ inet:${ARC_MILTER_ADDR}, default_action=tempfail }"
fi
postconf -e "milter_protocol = 6"
postconf -e "smtpd_milters = ${_milters}"
postconf -e "non_smtpd_milters ="

_sasldb_user "${SASL_USER}" "${SASL_PASSWORD}"

# relay-fwd is the only client, so the per-client limit bounds all forwarded
# mail. The exception list is emptied, so the limit applies also when
# mynetworks holds the address of relay-fwd.
if [ "${RATE_LIMIT}" -gt 0 ]; then
    postconf -e "smtpd_client_message_rate_limit = ${RATE_LIMIT}"
    postconf -e "smtpd_client_event_limit_exceptions ="
    postconf -e "anvil_rate_time_unit = 60s"
fi

# 587 for relay-fwd, with a login. 25 only with an SRS domain, and only for
# it: no permit_mynetworks there (a load balancer may hand over connections
# from a node address inside mynetworks), no login, srs-milter alone, which
# refuses at RCPT every address it does not turn back. Its tempfail holds
# mail to the SRS domain only, the one domain this listener takes.
postconf -MX smtp/inet
if [ -n "${SRS_DOMAIN}" ]; then
    cat >> /etc/postfix/master.cf << EOF
smtp      inet  n       -       n       -       -       smtpd
  -o syslog_name=postfix/srs
  -o smtpd_tls_security_level=may
  -o smtpd_sasl_auth_enable=no
  -o smtpd_helo_required=yes
  -o smtpd_relay_restrictions=reject_unauth_destination
  -o smtpd_recipient_restrictions=reject_non_fqdn_recipient,reject_unauth_destination,check_recipient_access,regexp:/etc/postfix/srs-recipients.regexp,reject
  -o smtpd_milters={inet:${SRS_MILTER_ADDR},default_action=tempfail}
EOF
fi
cat >> /etc/postfix/master.cf << EOF
submission inet n       -       n       -       -       smtpd
  -o syslog_name=postfix/submission
  -o smtpd_tls_security_level=encrypt
  -o smtpd_sasl_auth_enable=yes
  -o smtpd_relay_restrictions=permit_sasl_authenticated,reject
  -o milter_macro_daemon_name=ORIGINATING
EOF
