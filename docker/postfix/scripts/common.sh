#!/bin/sh
MAIL_DOMAIN="${MAIL_DOMAIN:-example.com}"
MAIL_HOSTNAME="${MAIL_HOSTNAME:-mail.example.com}"
MAIL_MYNETWORKS="${MAIL_MYNETWORKS:-127.0.0.0/8}"
MAIL_DOMAINS="${MAIL_DOMAINS:-${MAIL_DOMAIN}}"

postconf -e "myhostname = ${MAIL_HOSTNAME}"
postconf -e "smtp_helo_name = ${MAIL_HOSTNAME}"
postconf -e "mydomain = ${MAIL_DOMAIN}"
postconf -e "myorigin = ${MAIL_DOMAIN}"
postconf -e "inet_interfaces = all"
postconf -e "inet_protocols = ipv4"
postconf -e "mydestination = localhost"
postconf -e "biff = no"
postconf -e "append_dot_mydomain = no"
postconf -e "alias_maps ="
postconf -e "alias_database ="
postconf -e "maillog_file = /dev/stdout"
postconf -e "mynetworks = ${MAIL_MYNETWORKS}"
postconf -e "smtpd_banner = \$myhostname ESMTP"

# The user database: DB_DRIVER mysql (default) or pgsql. The MYSQL_* names
# serve both drivers; they keep their names for the Secrets that exist.
DB_DRIVER="${DB_DRIVER:-mysql}"
MYSQL_HOST="${MYSQL_HOST:-localhost}"
MYSQL_USER="${MYSQL_USER:-postfix}"
MYSQL_PASSWORD="${MYSQL_PASSWORD:-}"
MYSQL_DBNAME="${MYSQL_DBNAME:-yarilo}"
case "${DB_DRIVER}" in
    mysql|pgsql) ;;
    *) echo "FATAL: DB_DRIVER=${DB_DRIVER}: want mysql or pgsql" >&2; exit 1 ;;
esac

# _urlenc <text>: percent-encoding for a PostgreSQL connection URI; only the
# unreserved characters stay as they are.
_urlenc() {
    printf '%s' "$1" | od -An -v -tx1 | tr -s ' ' '\n' | while read -r _h; do
        [ -n "${_h}" ] || continue
        case "${_h}" in
            2d|2e|5f|7e|3[0-9]|4[1-9a-f]|5[0-9a]|6[1-9a-f]|7[0-9a])
                # shellcheck disable=SC2059 # an octal escape built here
                printf "\\$(printf '%03o' "0x${_h}")" ;;
            *) printf '%%%s' "$(printf '%s' "${_h}" | tr 'a-f' 'A-F')" ;;
        esac
    done
}

# _db_map <name>: the lookup table of <name> for the driver.
_db_map() { printf '%s:/etc/postfix/%s-%s.cf' "${DB_DRIVER}" "${DB_DRIVER}" "$1"; }

# _gen_db_cf <name> <query>: /etc/postfix/<driver>-<name>.cf. mysql keeps
# its TLS setting tls_verify_cert; pgsql has TLS only in a connection URI
# (sslmode), and with a URI the user, password and dbname settings are
# ignored, so they go into it.
_gen_db_cf() {
    local _file
    _file="/etc/postfix/${DB_DRIVER}-$1.cf"
    if [ "${DB_DRIVER}" = pgsql ]; then
        printf 'hosts = postgresql://%s:%s@%s/%s?sslmode=prefer\nquery = %s\n' \
            "$(_urlenc "${MYSQL_USER}")" "$(_urlenc "${MYSQL_PASSWORD}")" "${MYSQL_HOST}" \
            "$(_urlenc "${MYSQL_DBNAME}")" "$2" > "${_file}"
    else
        printf 'hosts = %s\nuser = %s\npassword = %s\ndbname = %s\nquery = %s\ntls_verify_cert = no\n' \
            "${MYSQL_HOST}" "${MYSQL_USER}" "${MYSQL_PASSWORD}" "${MYSQL_DBNAME}" "$2" > "${_file}"
    fi
    chmod 640 "${_file}"
}

# One text for both databases: active = '1' compares with a numeric and a
# boolean column alike. Aliases: the alias row of the address, else the
# mailbox itself, else the catch-all of the domain (#57).
_gen_db_cf domains \
    "SELECT domain FROM domain WHERE domain='%s' AND active='1'"
_gen_db_cf aliases \
    "SELECT goto FROM alias WHERE address='%s' AND active='1' UNION ALL SELECT username FROM mailbox WHERE username='%s' AND active='1' AND NOT EXISTS (SELECT 1 FROM alias WHERE address='%s' AND active='1') UNION ALL SELECT goto FROM alias WHERE address='@%d' AND active='1' AND NOT EXISTS (SELECT 1 FROM alias WHERE address='%s' AND active='1') AND NOT EXISTS (SELECT 1 FROM mailbox WHERE username='%s' AND active='1')"
_gen_db_cf mailbox \
    "SELECT username FROM mailbox WHERE username='%s' AND active='1'"

postconf -e "smtp_tls_security_level = may"
postconf -e "smtp_tls_CAfile = /etc/ssl/certs/ca-certificates.crt"
postconf -e "smtp_tls_loglevel = 1"

if [ -f "/run/postfix/tls/tls.crt" ]; then
    postconf -e "smtpd_tls_cert_file = /run/postfix/tls/tls.crt"
    postconf -e "smtpd_tls_key_file = /run/postfix/tls/tls.key"
    postconf -e "smtpd_tls_security_level = may"
    postconf -e "smtpd_tls_loglevel = 1"
fi

# _sasldb_user <user> <password>: one SASL account in sasldb for smtpd.
_sasldb_user() {
    cat > /etc/postfix/sasl/smtpd.conf << 'SASLCF'
pwcheck_method: auxprop
auxprop_plugin: sasldb
sasldb_path: /etc/sasldb2
mech_list: PLAIN LOGIN
SASLCF
    cp /etc/postfix/sasl/smtpd.conf /etc/sasl2/smtpd.conf
    printf '%s' "$2" | saslpasswd2 -c -f /etc/sasldb2 -u "${MAIL_DOMAIN}" -p "$1"
    [ -f /etc/sasldb2 ] || { echo "FATAL: saslpasswd2 did not create /etc/sasldb2" >&2; exit 1; }
    chown postfix:postfix /etc/sasldb2
    chmod 640 /etc/sasldb2
    postconf -e "smtpd_sasl_type = cyrus"
    postconf -e "smtpd_sasl_path = smtpd"
    postconf -e "smtpd_sasl_security_options = noanonymous"
    postconf -e "cyrus_sasl_config_path = /etc/sasl2"
}
