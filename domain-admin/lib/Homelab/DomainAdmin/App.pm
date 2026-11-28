package Homelab::DomainAdmin::App;
use Mojo::Base 'Mojolicious', -signatures;

use Homelab::Common::Config qw(load_config);
use Homelab::Common::DB qw(runtime_pg);
use Homelab::Common::Health qw(mount_health_route);
use Homelab::Common::Registry qw(register_recurring);
use Homelab::Common::AuthClient qw(introspect);
use Homelab::DomainAdmin::PowerDNS;
use Homelab::DomainAdmin::App::Controller::Dkim;

has 'pg';
has 'api_base';
has 'powerdns';

sub startup ($self) {
    my $config = load_config('HOMELAB_DOMAIN_ADMIN_CONFIG', '/etc/homelab/domain-admin/config.yml');
    $self->config($config);

    my $srv = $config->{server} // {};
    $self->config(hypnotoad => {
        listen   => [$srv->{listen} // 'http://127.0.0.1:2511'],
        pid_file => $srv->{pid_file} // '/var/lib/homelab/domain-admin-hypnotoad.pid',
        workers  => $srv->{workers} // 2,
    });

    $self->pg(runtime_pg(%{ $config->{database} }));
    $self->api_base($config->{homelab_api}{base_url} // die "config: homelab_api.base_url is required\n");

    my $pdns_cfg = $config->{powerdns} // die "config: powerdns.* is required (see config/domain-admin.example.yml)\n";
    # die(...) MUST be parenthesized here: bare `die "msg"` is a
    # low-precedence list operator that otherwise swallows every
    # subsequent comma-separated argument in this ->new(...) call as
    # ITS OWN (never-evaluated, since // already short-circuited)
    # argument list -- silently dropping api_key from the constructor
    # entirely rather than raising the intended error. Caught by a real
    # `homelab-cli dns domains add` call failing PowerDNS auth with a
    # genuinely blank API key, not by inspection -- see README.md.
    $self->powerdns(Homelab::DomainAdmin::PowerDNS->new(
        base_url => $pdns_cfg->{api_base_url} // die("config: powerdns.api_base_url is required\n"),
        api_key  => $pdns_cfg->{api_key} // die("config: powerdns.api_key is required\n"),
    ));

    mount_health_route($self, check => sub {
        $self->pg->db->query('SELECT 1');
        return 1;
    });

    my $me = $config->{registry} // {};
    if ($me->{host} && $me->{port}) {
        register_recurring(
            api_base => $self->api_base, feature_name => 'homelab-domain-admin',
            host => $me->{host}, port => $me->{port}, health_check_url => '/health',
            description => 'DNS/domain/DKIM/recipient-access admin, serves /api/v1/domains/*'
                . ' (talks to a remote PowerDNS API - see `homelab-cli admin fleet status`)',
            log => $self->log,
        );
    }

    # Shared per-request auth check -- every route in this service
    # requires an authenticated caller who ALSO holds site_admin (there
    # is no legitimate non-admin use case for DNS/DKIM/mail-routing
    # control, unlike drive/mail's inherently per-user self-service).
    # Now enforceable because homelab-api's /auth/introspect response
    # was extended with a `roles` field specifically for this (Phase 5)
    # -- Homelab::Common::AuthClient::introspect() needed zero code
    # change itself, it already returns the JSON body verbatim.
    # Renders 401/403 itself and returns undef on failure, so callers
    # can just do `my $email = $c->authenticated_email or return;`
    # exactly as before -- this tightens what "authenticated" already
    # meant here rather than adding a second helper every controller
    # would need to remember to also call.
    $self->helper(authenticated_email => sub ($c) {
        my ($jwt) = ($c->req->headers->authorization // '') =~ /^Bearer\s+(.+)$/;
        unless ($jwt) {
            $c->render(json => { error => 'not logged in' }, status => 401);
            return undef;
        }
        my $result = introspect($jwt, api_base => $self->api_base);
        unless ($result) {
            $c->render(json => { error => 'not logged in' }, status => 401);
            return undef;
        }
        unless (grep { $_ eq 'site_admin' } @{ $result->{roles} // [] }) {
            $c->render(json => { error => 'site_admin role required' }, status => 403);
            return undef;
        }
        # Stashed, not returned -- changing this helper's return shape
        # to a list would silently break every existing single-scalar
        # caller (`my $email = $c->authenticated_email or return;`
        # evaluated in scalar context takes the LAST list element via
        # the comma operator, not the first). Audit call sites read
        # $c->stash('current_jti') instead.
        $c->stash(current_jti => $result->{jti});
        return $result->{email};
    });

    # system_agent twin of authenticated_email: for internal, machine-only
    # callers that hold an agent credential rather than a human site_admin
    # login. Today the ONE user is the cert server's ACME DNS-01 hook (see
    # acme_challenge_* in Controller::Dns) -- it needs to write a
    # _acme-challenge TXT during issuance, and giving a host a site_admin
    # credential just for that would be a far larger grant than the job
    # needs. The route itself constrains WHAT may be written; this helper
    # only establishes WHO is asking.
    $self->helper(authenticated_system_agent => sub ($c) {
        my ($jwt) = ($c->req->headers->authorization // '') =~ /^Bearer\s+(.+)$/;
        unless ($jwt) {
            $c->render(json => { error => 'not logged in' }, status => 401);
            return undef;
        }
        my $result = introspect($jwt, api_base => $self->api_base);
        unless ($result) {
            $c->render(json => { error => 'not logged in' }, status => 401);
            return undef;
        }
        unless (grep { $_ eq 'system_agent' } @{ $result->{roles} // [] }) {
            $c->render(json => { error => 'system_agent role required' }, status => 403);
            return undef;
        }
        $c->stash(current_jti => $result->{jti});
        return $result->{email};
    });

    # Same JWT check as authenticated_email above, minus the site_admin
    # requirement -- the one self-service exception in this otherwise
    # entirely site_admin-only service: GET .../mail-aliases/mine lets
    # ANY authenticated user see their own send/receive grants, same
    # "owner always sees their own" split homelab-worker's own
    # /internal/v1/jobs already established.
    $self->helper(authenticated_email_any => sub ($c) {
        my ($jwt) = ($c->req->headers->authorization // '') =~ /^Bearer\s+(.+)$/;
        unless ($jwt) {
            $c->render(json => { error => 'not logged in' }, status => 401);
            return undef;
        }
        my $result = introspect($jwt, api_base => $self->api_base);
        unless ($result) {
            $c->render(json => { error => 'not logged in' }, status => 401);
            return undef;
        }
        $c->stash(current_jti => $result->{jti});
        return $result->{email};
    });

    # site_admin OR a specific capability -- for abilities this otherwise
    # site_admin-only service deliberately exposes to a NON-site_admin
    # group that's been granted a named permission (e.g. domains.catchall
    # for the catch-all routing area). Reuses introspect's ?capability=,
    # the same mechanism homelab-api's _has_capability_p answers (site_admin
    # always wins there, so a site_admin passes even without the row).
    # Renders 401/403 + returns undef on failure, exactly like
    # authenticated_email, so callers stay `my $email = ... or return;`.
    $self->helper(authenticated_email_with_capability => sub ($c, $cap) {
        my ($jwt) = ($c->req->headers->authorization // '') =~ /^Bearer\s+(.+)$/;
        unless ($jwt) {
            $c->render(json => { error => 'not logged in' }, status => 401);
            return undef;
        }
        my $result = introspect($jwt, api_base => $self->api_base, capability => $cap);
        unless ($result) {
            $c->render(json => { error => 'not logged in' }, status => 401);
            return undef;
        }
        my $ok = (grep { $_ eq 'site_admin' } @{ $result->{roles} // [] })
            || $result->{has_capability};
        unless ($ok) {
            $c->render(json => { error => "capability '$cap' required" }, status => 403);
            return undef;
        }
        $c->stash(current_jti => $result->{jti});
        return $result->{email};
    });

    # NOT a human -- checks for the system_agent role instead, same
    # introspect()-based mechanism as the two helpers above (this
    # service doesn't hold the JWT signing secret, unlike homelab-api's
    # own in-process _require_system_agent). The only caller today is
    # homelab-block-link's own web service, presenting its own host's
    # homelab-agent credential (Homelab::Common::Registry::
    # system_agent_token) to reach the on_behalf recipient-access
    # route below -- same shape as homelab-invite's identical helper,
    # reused verbatim rather than re-derived.
    $self->helper(authenticated_system_agent => sub ($c) {
        my ($jwt) = ($c->req->headers->authorization // '') =~ /^Bearer\s+(.+)$/;
        unless ($jwt) {
            $c->render(json => { error => 'authentication required' }, status => 401);
            return undef;
        }
        my $result = introspect($jwt, api_base => $self->api_base);
        unless ($result && grep { $_ eq 'system_agent' } @{ $result->{roles} // [] }) {
            $c->render(json => { error => 'system_agent role required' }, status => 403);
            return undef;
        }
        return 1;
    });

    # Marks that PowerDNS needs a restart before a just-written zone/
    # record NAME becomes servable (see README.md's "PowerDNS caches its
    # zone list at process start" gotcha) -- a plain upsert on a
    # single-row table, so a burst of writes collapses into one pending
    # restart rather than queuing several.
    $self->helper(mark_pending_restart => sub ($c, $reason) {
        $c->app->pg->db->query(
            q{INSERT INTO domainadmin.pending_restart (id, reason, marked_at) VALUES (TRUE, ?, NOW())
              ON CONFLICT (id) DO UPDATE SET reason = EXCLUDED.reason, marked_at = NOW()},
            $reason,
        );
    });

    # Bare lowercase controller name -- Mojolicious prepends this app's
    # own namespace (Homelab::DomainAdmin::App::Controller::*) itself;
    # spelling the full namespace out here would break resolution (it
    # would try to camelize the WHOLE "App::Controller::Domains" string
    # as one segment). Matches homelab-mailbridge's own '#'-shorthand
    # routes exactly.
    # :domain needs an explicit placeholder regex -- Mojolicious's default
    # placeholder pattern excludes "." (reserved for :name.format-style
    # extension detection, e.g. a route ending in :id matching "5.json"
    # as id=5 format=json), so an unqualified :domain silently truncates
    # any real domain at its first dot ("test.forge.name" -> "test").
    # Caught by a real `homelab-cli dns domains show test.forge.name`
    # call 404ing, not by inspection -- every route below that embeds
    # :domain needs this same [domain => qr/[^\/]+/] override, not just
    # the first one.
    my $r = $self->routes;
    $r->get('/internal/v1/domains')            ->to('domains#list');
    $r->post('/internal/v1/domains')           ->to('domains#create');

    # Registered BEFORE the /:domain catch-all routes below on purpose --
    # Mojolicious tries routes in registration order, and an unqualified
    # :domain placeholder would otherwise greedily match the literal path
    # segment "recipient-access" too (domain="recipient-access"), routing
    # to domains#show instead of recipient_access#list. Same
    # :recipient-truncates-at-the-first-dot risk as :domain elsewhere in
    # this file applies here too -- a real email address always has one
    # ("user@test.forge.name") -- so this needs the identical
    # placeholder-regex override, applied up front this time rather than
    # found by a failing CLI call again.
    # /mine registered before the plain list/upsert routes and well
    # before the :recipient catch-all below, same "mine" ---
    # self-service tier established by mail-aliases/mine, reused here
    # (see App.pm's authenticated_email_any helper and README.md's
    # "Self-service address blocking" section).
    $r->get('/internal/v1/domains/recipient-access/mine')                        ->to('recipient_access#list_mine');
    $r->post('/internal/v1/domains/recipient-access/mine')                       ->to('recipient_access#create_mine');
    $r->delete('/internal/v1/domains/recipient-access/mine/:recipient' => [recipient => qr/[^\/]+/])->to('recipient_access#delete_mine');
    $r->get('/internal/v1/domains/recipient-access')                             ->to('recipient_access#list');
    $r->post('/internal/v1/domains/recipient-access')                            ->to('recipient_access#upsert');
    $r->delete('/internal/v1/domains/recipient-access/:recipient' => [recipient => qr/[^\/]+/])->to('recipient_access#delete_entry');
    # Server-to-server only (system_agent role) -- the one route that
    # can create a recipient_access row attributed to a DIFFERENT
    # user's user_email than the caller's own. Every other route above
    # deliberately has no such capability (see RecipientAccess.pm's own
    # comment on `list`'s ?user= param: "no route letting them create/
    # remove on that user's behalf"). Registered after 'mine' and the
    # plain admin routes for readability; no ordering risk with them
    # (distinct literal path segment, not a placeholder).
    $r->post('/internal/v1/domains/recipient-access/on-behalf')                  ->to('recipient_access#on_behalf');

    # Same registration-order requirement as recipient-access above --
    # "mail-aliases" is a single path segment right where an unqualified
    # :domain catch-all would otherwise greedily match it
    # (domain="mail-aliases"). GET .../mail-aliases/mine has no
    # :source_pattern sibling route at the GET verb, so it can't
    # collide with the PATCH/DELETE :source_pattern routes below either
    # way, but is registered first regardless for readability.
    $r->get('/internal/v1/domains/mail-aliases/mine')                            ->to('mail_aliases#mine');
    $r->get('/internal/v1/domains/mail-aliases')                                 ->to('mail_aliases#list');
    $r->post('/internal/v1/domains/mail-aliases')                                ->to('mail_aliases#create');
    $r->patch('/internal/v1/domains/mail-aliases/:source_pattern' => [source_pattern => qr/[^\/]+/])->to('mail_aliases#update');
    $r->delete('/internal/v1/domains/mail-aliases/:source_pattern' => [source_pattern => qr/[^\/]+/])->to('mail_aliases#delete_entry');

    # Post-cutover #67: the per-user "reply from the alias a message was
    # sent to" switch -- self-service only (authenticated_email_any), same
    # tier as mail-aliases/mine; registered before the greedy /:domain
    # routes for the same reason as every literal segment above.
    $r->get('/internal/v1/domains/mail-reply-identity/mine')->to('mail_reply_identity#mine');
    $r->put('/internal/v1/domains/mail-reply-identity/mine')->to('mail_reply_identity#set_mine');

    # Domain catch-all routing ("all mail for a domain -> one mailbox").
    # Literal "catch-alls" registered here BEFORE the /:domain routes below
    # for the same greedy-:domain-placeholder reason as mail-aliases above.
    $r->get('/internal/v1/domains/catch-alls')->to('mail_aliases#list_catchalls');

    # Per-user masking domain (post-cutover #75). Literal routes, before the
    # greedy /:domain below. The POST is system_agent-gated, the /mine GET is
    # the authenticated user asking for their own (both checked in the controller).
    $r->get('/internal/v1/domains/personal-domain/mine')->to('mail_aliases#personal_domain_mine');
    $r->post('/internal/v1/domains/personal-domain')->to('mail_aliases#ensure_personal_domain');

    # Same registration-order requirement as recipient-access/mail-
    # aliases above -- "mail-managed" is a literal path segment right
    # where an unqualified :domain catch-all would otherwise greedily
    # match it (domain="mail-managed"). system_agent-gated, not
    # site_admin -- see Domains::mail_managed's own comment for why.
    $r->get('/internal/v1/domains/mail-managed/:domain' => [domain => qr/[^\/]+/])->to('domains#mail_managed');

    $r->get('/internal/v1/domains/:domain'    => [domain => qr/[^\/]+/])->to('domains#show');
    $r->patch('/internal/v1/domains/:domain'  => [domain => qr/[^\/]+/])->to('domains#update');
    $r->delete('/internal/v1/domains/:domain' => [domain => qr/[^\/]+/])->to('domains#disable');

    # Per-domain catch-all (the '@domain' mail_alias) -- inbound-forwarding
    # semantics (ensures mail_enabled=true), see MailAliases::set_catchall.
    $r->get('/internal/v1/domains/:domain/catch-all'    => [domain => qr/[^\/]+/])->to('mail_aliases#get_catchall');
    $r->put('/internal/v1/domains/:domain/catch-all'    => [domain => qr/[^\/]+/])->to('mail_aliases#set_catchall');
    $r->delete('/internal/v1/domains/:domain/catch-all' => [domain => qr/[^\/]+/])->to('mail_aliases#clear_catchall');

    # ACME DNS-01 challenge records. Deliberately SEPARATE from the general
    # dns/records routes above: those are site_admin-only, while this pair is
    # system_agent-gated so the cert server can solve a challenge with the
    # agent credential it already has. The controller hard-restricts these to
    # _acme-challenge* TXT records, so holding an agent token does NOT confer
    # the ability to edit arbitrary DNS -- which is the whole point of not
    # simply relaxing the gate on dns/records.
    $r->post('/internal/v1/domains/:domain/acme-challenge'   => [domain => qr/[^\/]+/])->to('dns#acme_challenge_set');
    $r->delete('/internal/v1/domains/:domain/acme-challenge' => [domain => qr/[^\/]+/])->to('dns#acme_challenge_clear');

    $r->get('/internal/v1/domains/:domain/dns/records'    => [domain => qr/[^\/]+/])->to('dns#list_records');
    $r->post('/internal/v1/domains/:domain/dns/records'   => [domain => qr/[^\/]+/])->to('dns#upsert_record');
    $r->delete('/internal/v1/domains/:domain/dns/records' => [domain => qr/[^\/]+/])->to('dns#delete_record');

    # DKIM -- :selector never contains a dot in practice (date+letter,
    # e.g. "20260911a"), but the same [^\/]+ override costs nothing and
    # avoids ever rediscovering the :domain-style truncation bug for it.
    $r->get('/internal/v1/domains/:domain/dkim/selectors'  => [domain => qr/[^\/]+/])->to('dkim#list');
    $r->post('/internal/v1/domains/:domain/dkim/rotate'    => [domain => qr/[^\/]+/])->to('dkim#rotate');
    $r->post('/internal/v1/domains/:domain/dkim/:selector/activate' => [domain => qr/[^\/]+/, selector => qr/[^\/]+/])->to('dkim#activate');
    $r->post('/internal/v1/domains/:domain/dkim/:selector/retire'   => [domain => qr/[^\/]+/, selector => qr/[^\/]+/])->to('dkim#retire');
    $r->delete('/internal/v1/domains/:domain/dkim/:selector'        => [domain => qr/[^\/]+/, selector => qr/[^\/]+/])->to('dkim#cancel');

    # --- DMARC aggregate report review (site_admin) ----------------------
    # Read-only by design: reports are fetched by homelab-dmarc-ingest.timer,
    # not on request, so nothing here can trigger a mailbox fetch and a slow
    # or unreachable IMAP server can never make these endpoints hang.
    #
    # Paths are /internal/v1/dmarc/* rather than /internal/v1/domains/dmarc/*
    # so homelab-api can gateway them as /api/v1/dmarc/* -- a sibling of
    # /api/v1/domains/*, not a child of it. These are a per-domain feedback
    # feed, not another attribute of a domain row.
    $r->get('/internal/v1/dmarc/status')  ->to('dmarc#status');
    $r->get('/internal/v1/dmarc/summary') ->to('dmarc#summary');
    $r->get('/internal/v1/dmarc/sources') ->to('dmarc#sources');
    $r->get('/internal/v1/dmarc/reports') ->to('dmarc#reports');
    $r->get('/internal/v1/dmarc/reports/:id' => [id => qr/\d+/])->to('dmarc#report');

    # Restart-debounce timer: fires every 10s, but only actually restarts
    # pdns if a write was marked >=10s ago (the debounce window -- lets
    # one composite "add domain" operation's several writes settle
    # before paying for a restart) and claims the row via FOR UPDATE
    # SKIP LOCKED so a multi-worker hypnotoad (workers => 2 above) never
    # races two workers into restarting pdns at once.
    Mojo::IOLoop->recurring(10 => sub { $self->_maybe_restart_pdns });

    # DKIM retiring->retired timer: fires every 60s, claims at most one
    # due row (next_action_at <= NOW()) via FOR UPDATE SKIP LOCKED so a
    # multi-worker hypnotoad never races two workers into retiring the
    # same selector twice -- same pattern as _maybe_restart_pdns above.
    # Deliberately NOT built on Homelab::Common::Queue/Minion -- see
    # README.md and the project plan for why (undocumented/unused
    # bootstrap story in this codebase; not a prerequisite worth taking
    # on for this one timer).
    Mojo::IOLoop->recurring(60 => sub { $self->_maybe_retire_dkim_selector });

    # DKIM data-plane reconcile: every signer host makes its LOCAL
    # /etc/opendkim match the DB (materializing keys from the envelope-
    # encrypted DB copy, rebuilding KeyTable/SigningTable, reloading
    # opendkim iff something changed). This is what lets any host in the
    # postfix pool sign independently and lets a rebooted/new signer
    # self-heal to current state -- see Controller::Dkim's HA notes.
    # Idempotent + per-host-local, so running it on every host (and both
    # hypnotoad workers) is safe. One prompt run shortly after boot, then
    # every 60s as the steady-state safety net (control-plane ops also
    # call it inline on the active host for instant convergence).
    Mojo::IOLoop->timer(5 => sub { $self->_materialize_dkim });
    Mojo::IOLoop->recurring(60 => sub { $self->_materialize_dkim });

    # #67: domainadmin.mail_received_via grows by one row per inbound
    # message that went to an alias (written by the block-link milter on
    # the mail pool); prune what no reply could sensibly refer to any more.
    # Hourly, batched, FOR UPDATE SKIP LOCKED -- same reasoning as the two
    # timers above for a multi-worker hypnotoad on three hosts.
    Mojo::IOLoop->timer(120 => sub { $self->_prune_received_via });
    Mojo::IOLoop->recurring(3600 => sub { $self->_prune_received_via });

    return;
}

sub _prune_received_via ($self) {
    my $days = $self->config->{reply_identity}{retention_days} // 400;
    eval {
        my $n = $self->pg->db->query(
            q{DELETE FROM domainadmin.mail_received_via WHERE id IN (
                  SELECT id FROM domainadmin.mail_received_via
                   WHERE received_at < NOW() - (? || ' days')::INTERVAL
                   ORDER BY id LIMIT 5000 FOR UPDATE SKIP LOCKED)},
            $days,
        )->rows;
        $self->log->info("mail_received_via: pruned $n row(s) older than $days days") if $n;
    };
    $self->log->warn("mail_received_via prune failed: $@") if $@;
    return;
}

sub _materialize_dkim ($self) {
    eval { Homelab::DomainAdmin::App::Controller::Dkim::_materialize_dkim($self) };
    # Log a persistently failing materialize ONCE per transition, not every
    # 60s tick (post-cutover #110 audit; same idiom as register_recurring).
    if ($@) {
        $self->log->warn("periodic DKIM materialize failed: $@") unless $self->{_dkim_mat_failed};
        $self->{_dkim_mat_failed} = 1;
    }
    else {
        $self->log->info('periodic DKIM materialize: recovered') if delete $self->{_dkim_mat_failed};
    }
    return;
}

sub _maybe_retire_dkim_selector ($self) {
    my $db = $self->pg->db;
    my $tx = $db->begin;
    my $row = $db->query(
        q{SELECT s.*, d.domain_name FROM domainadmin.dkim_selectors s
          JOIN domainadmin.domains d ON d.id = s.domain_id
          WHERE s.state = 'retiring' AND s.next_action_at <= NOW() FOR UPDATE OF s SKIP LOCKED LIMIT 1},
    )->hash;
    return unless $row;

    # CLAIM the row while STILL holding the FOR UPDATE lock. The previous
    # code committed (released the lock) before doing the slow _do_retire
    # I/O, so a second timer -- on another host or worker, since this is a
    # per-process Mojo timer, NOT gated by the HAProxy active/passive
    # election -- could re-select the same still-due 'retiring' row and
    # run _do_retire twice (double PowerDNS delete etc.). A lease-style
    # claim (push next_action_at out) that runs inside the lock means
    # exactly one process wins; if _do_retire then fails, the row is still
    # 'retiring' with next_action_at a few minutes out, so it retries on
    # its own instead of being lost.
    my $claimed = $db->query(
        q{UPDATE domainadmin.dkim_selectors
          SET next_action_at = NOW() + INTERVAL '5 minutes'
          WHERE id = ? AND state = 'retiring' AND next_action_at <= NOW() RETURNING id},
        $row->{id},
    )->hash;
    $tx->commit;    # release the lock now that the claim is persisted
    return unless $claimed;

    $self->log->info("auto-retiring DKIM selector $row->{selector} ($row->{domain_name})");
    my $c = $self->build_controller;
    eval { Homelab::DomainAdmin::App::Controller::Dkim::_do_retire($c, $row->{domain_name}, $row) };
    $self->log->warn("auto-retire of $row->{selector} ($row->{domain_name}) failed: $@") if $@;
    return;
}

sub _maybe_restart_pdns ($self) {
    my $db = $self->pg->db;
    my $tx = $db->begin;
    my $row = $db->query(
        q{SELECT reason FROM domainadmin.pending_restart WHERE id = TRUE
          AND marked_at <= NOW() - INTERVAL '10 seconds' FOR UPDATE SKIP LOCKED},
    )->hash;
    return unless $row;

    $db->query('DELETE FROM domainadmin.pending_restart WHERE id = TRUE');
    $tx->commit;

    $self->log->info("restarting pdns ($row->{reason})");

    # Unconditionally assumed PowerDNS was on this same host -- true
    # only for the original co-located deployment topology. Once this
    # package moved onto homelab-postfix's own host instead (its real,
    # documented "must co-locate with OpenDKIM" requirement -- see
    # README.md's "Deployment topology" -- while PowerDNS itself stayed
    # put), every restart attempt failed with "Unit pdns.service not
    # found", silently, on a 10-second recurring timer, forever. Found
    # live via that exact log line appearing right after a real
    # `dns domains add`, not from reading this code in isolation. Empty
    # practical impact turned out to be smaller than the "no reload
    # path at all" README warning implies -- PowerDNS's gpgsql backend
    # answered real queries for the brand-new zone/record immediately,
    # restart or no restart, confirmed with a real `dig` -- but a
    # master/slave topology's NOTIFY-to-slaves behavior on zone changes
    # very plausibly still depends on this actually running, so it's
    # fixed here rather than left as "apparently harmless."
    # NOT the same local-or-SSH-or-manual tiering used by
    # homelab-bootstrap-app-role/-pgbouncer-entry elsewhere in this
    # project, deliberately: those run from postinst, as root, with
    # root's own already-established SSH trust available. This runs at
    # *runtime*, from inside the app, as the unprivileged `homelab`
    # service user (see systemd/homelab-domain-admin.service's
    # User=homelab) -- which has no SSH key of its own and never should
    # (giving a network-facing service user standing SSH access to
    # another host is a real privilege-escalation surface, not a gap to
    # casually close). So: local restart via the existing narrow
    # sudoers grant when co-located, and a clear, actionable log
    # message when not -- never a doomed SSH attempt as `homelab` that
    # would just fail a different way. A real cross-host restart path
    # (if the NOTIFY-to-slaves behavior below ever actually needs it in
    # practice) belongs in its own scoped follow-up, with its own
    # deliberately-provisioned credential -- not improvised here.
    my $pdns_host = eval { Mojo::URL->new($self->powerdns->base_url)->host } // '';
    if ($pdns_host eq '' || $pdns_host eq '127.0.0.1' || $pdns_host eq 'localhost') {
        system('/usr/bin/sudo', '/usr/bin/systemctl', 'restart', 'pdns');
        $self->log->warn('pdns restart may have failed (exit code ' . ($? >> 8) . ')') if $? != 0;
    }
    else {
        # Not a hard failure: PowerDNS's gpgsql backend has been
        # confirmed (real `dig` query, immediately after a real write,
        # no restart) to serve brand-new zones/records without this at
        # all. This restart is believed to matter only for NOTIFY-ing
        # slave nameservers of the change -- untested in this topology,
        # since no slave is configured -- so this stays a loud log
        # line, not a thrown error that would fail the write itself.
        $self->log->warn("pdns runs on a different host ($pdns_host) than this service -- "
            . "cannot restart it locally. Real DNS resolution has been confirmed to keep "
            . "working without this (PowerDNS's gpgsql backend serves new zones/records live), "
            . "but if this deployment ever adds a slave nameserver, restart pdns by hand on "
            . "$pdns_host now so it NOTIFYs it of this change ($row->{reason}).");
    }
    return;
}

1;
