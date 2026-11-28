#!/bin/bash
# Ensure every existing @mailmasker.org account has its personal masking domain
# (post-cutover #75) -- RUN ON THE ADMIN WORKSTATION.
#
#   ./personal-domain-backfill.sh --verify    # read-only: who is missing one
#   ./personal-domain-backfill.sh --apply      # provision the missing ones
#
# WHY. New signups get their <label>.mailmasker.org at acceptance (the invite
# hook). Existing accounts predate that, so this one-time (idempotent) backfill
# reconciles them. The provisioning route is system_agent-gated and the fleet's
# user list is site_admin-only, so this enumerates real mailboxes from the DB
# directly (read-only) and calls the idempotent route on a domain-admin node
# (which holds the system_agent credential) for each one.

set -uo pipefail
MODE=""
for a in "$@"; do case "$a" in --verify|--apply) MODE=$a ;; *) echo "usage: $0 --verify|--apply"; exit 1 ;; esac; done
[ -n "$MODE" ] || { echo "usage: $0 --verify|--apply"; exit 1; }

DB_NODE=${DB_NODE:-10.20.2.152}        # any DB node (pgbouncer-less read is fine via sudo -u postgres)
DA_NODE=${DA_NODE:-10.20.2.165}        # a domain-admin node (has the agent credential + the route on :2511)
DA_PORT=${DA_PORT:-2511}
BASE=${BASE:-mailmasker.org}
RED=$'\e[31m'; GRN=$'\e[32m'; YEL=$'\e[33m'; RST=$'\e[0m'

psql_db() { ssh -n -o ConnectTimeout=8 -o BatchMode=yes "$DB_NODE" "sudo -u postgres psql -d homelab -At -c \"$1\"" 2>/dev/null; }

# System mailboxes that exist as api.users rows but are not real people and must
# never get a personal masking domain (they are reserved names too). Override
# with SKIP_LOCALPARTS="a b c" if the fleet grows more.
SKIP_LOCALPARTS=${SKIP_LOCALPARTS:-"dmarc-reports noreply no-reply postmaster abuse admin hostmaster root mailer-daemon mailerdaemon security"}
declare -A SKIP; for lp in $SKIP_LOCALPARTS; do SKIP[$lp]=1; done

# Real user mailboxes: @BASE, active, NOT a system_agent account, not a system mailbox.
raw=$(psql_db "SELECT u.email FROM api.users u
    WHERE u.email LIKE '%@$BASE' AND u.active = TRUE
      AND NOT EXISTS (SELECT 1 FROM api.user_roles ur JOIN api.roles r ON r.id = ur.role_id
                      WHERE ur.user_id = u.id AND r.name = 'system_agent')
    ORDER BY u.email")
users=""
for email in $raw; do
    lp=${email%@*}
    [ -n "${SKIP[$lp]:-}" ] && continue
    users="$users $email"
done
# Who already has a personal domain.
have=$(psql_db "SELECT owner_email FROM domainadmin.domains WHERE kind = 'personal'")
declare -A HAVE; for e in $have; do HAVE[$e]=1; done

total=0; missing=0; done_ok=0; failed=0; missing_list=()
for email in $users; do
    total=$((total+1))
    if [ -n "${HAVE[$email]:-}" ]; then continue; fi
    missing=$((missing+1)); missing_list+=("$email")
done

echo "accounts: $total total, $((total-missing)) already have a personal domain, $missing missing"
if [ "$MODE" = --verify ]; then
    [ "$missing" -gt 0 ] && printf '  %smissing:%s %s\n' "$YEL" "$RST" "${missing_list[*]}"
    exit $(( missing > 0 ))
fi

# --apply: provision each missing one through the idempotent route on a DA node.
# One small Perl runner uploaded once, invoked per username.
# NB: no -n here -- the heredoc is this ssh's stdin (which -n would discard).
ssh -o ConnectTimeout=8 -o BatchMode=yes "$DA_NODE" "cat > /tmp/pd-backfill.pl" <<'PERL'
use strict; use warnings;
use Homelab::Common::Registry qw(system_agent_token);
use Mojo::UserAgent;
my ($port, $username) = @ARGV;
my $tok = eval { system_agent_token() } or do { print "ERR no-token\n"; exit 0 };
my $ua = Mojo::UserAgent->new(request_timeout => 15);
my $tx = $ua->post("http://127.0.0.1:$port/internal/v1/domains/personal-domain",
    { Authorization => "Bearer $tok" }, json => { username => $username });
my $j = eval { $tx->res->json } // {};
print(($tx->res->code // 0) == 200 ? "OK $j->{domain}\n"
    : "ERR " . ($tx->res->code // 0) . " " . (($tx->res->body // '') =~ s/\s+/ /gr) . "\n");
PERL

for email in "${missing_list[@]}"; do
    local_part=${email%@*}
    out=$(ssh -n -o ConnectTimeout=10 -o BatchMode=yes "$DA_NODE" "sudo perl /tmp/pd-backfill.pl '$DA_PORT' '$local_part' 2>/dev/null" | tail -1)
    if [[ "$out" == OK* ]]; then done_ok=$((done_ok+1)); printf '  %sok%s   %s -> %s\n' "$GRN" "$RST" "$email" "${out#OK }"
    else failed=$((failed+1)); printf '  %sFAIL%s %s (%s)\n' "$RED" "$RST" "$email" "$out"; fi
done
ssh -n -o ConnectTimeout=8 -o BatchMode=yes "$DA_NODE" 'rm -f /tmp/pd-backfill.pl' 2>/dev/null

echo "=== provisioned $done_ok, failed $failed (of $missing missing) ==="
exit $(( failed > 0 ))
