package Homelab::DomainAdmin::App::Controller::MailAliases;
use Mojo::Base 'Mojolicious::Controller', -signatures;
use Homelab::Common::AuditClient qw(enqueue);
use Homelab::DomainAdmin::MaskLabel qw(pick_label);

# GET /internal/v1/domains/mail-aliases[?destination=<email>]
sub list ($c) {
    $c->authenticated_email or return;
    my $destination = $c->param('destination');
    my $rows = $destination
        ? $c->app->pg->db->query(
            'SELECT * FROM domainadmin.mail_aliases WHERE destination = ? ORDER BY source_pattern',
            $destination,
          )->hashes->to_array
        : $c->app->pg->db->query(
            'SELECT * FROM domainadmin.mail_aliases ORDER BY source_pattern',
          )->hashes->to_array;
    return $c->render(json => $rows);
}

# POST /internal/v1/domains/mail-aliases {source_pattern, destination, send_enabled?}
# Auto-creates the backing domainadmin.domains row (mail_enabled=false,
# dns_managed=true) if the domain named by source_pattern doesn't exist
# yet -- one command instead of a separate `dns domains add --no-mail`
# step first (see README.md's "Multi-domain send-as" section). DKIM
# rotation only needs the domain ROW to exist (no dependency on
# mail_enabled), so this doesn't block DKIM setup, it just doesn't
# force it either -- that stays a deliberately separate, later step.
# dns_managed=true means a real PowerDNS zone is expected to exist
# (DKIM rotation publishes its TXT record into it) -- so, same as
# Domains::create, this actually creates the zone too, not just the
# DB row claiming one exists. A real bug caught by the actual e2e
# verification flow, not by inspection: an earlier version of this set
# dns_managed=true without ever calling create_zone, so DKIM rotation
# 404'd trying to PATCH a zone PowerDNS had never heard of.
sub create ($c) {
    my $email = $c->authenticated_email or return;
    my $body = $c->req->json // {};
    my ($source_pattern, $destination) = @{$body}{qw(source_pattern destination)};
    return $c->render(json => { error => 'source_pattern and destination are required' }, status => 400)
        unless $source_pattern && $destination;

    my ($domain_name) = $source_pattern =~ /\@(.+)$/;
    return $c->render(json => { error => 'source_pattern must contain a domain (e.g. "@forge.name" or "sales@forge.name")' }, status => 400)
        unless $domain_name;

    my $send_enabled = exists $body->{send_enabled} ? ($body->{send_enabled} ? 1 : 0) : 1;

    my $existing_domain = $c->app->pg->db->query('SELECT id FROM domainadmin.domains WHERE domain_name = ?', $domain_name)->hash;
    unless ($existing_domain) {
        my $zone_created = 0;
        eval {
            unless ($c->app->powerdns->zone_exists($domain_name)) {
                $c->app->powerdns->create_zone($domain_name);
                $zone_created = 1;
            }
        };
        if ($@) {
            return $c->render(json => { error => "DNS zone creation failed: $@" }, status => 502);
        }
        $c->mark_pending_restart("new zone: $domain_name") if $zone_created;

        $c->app->pg->db->query(
            'INSERT INTO domainadmin.domains (domain_name, mail_enabled, dns_managed, created_by) VALUES (?, false, true, ?)',
            $domain_name, $email,
        );
    }

    my $row = $c->app->pg->db->query(
        q{INSERT INTO domainadmin.mail_aliases (source_pattern, destination, send_enabled, created_by)
          VALUES (?, ?, ?, ?)
          ON CONFLICT (source_pattern) DO UPDATE
              SET destination = EXCLUDED.destination, send_enabled = EXCLUDED.send_enabled, updated_at = NOW()
          RETURNING *},
        $source_pattern, $destination, $send_enabled, $email,
    )->hash;
    # actor is whoever's making this API call; affected_user is the
    # GRANT'S DESTINATION -- a site_admin routing mail for someone else
    # is exactly the admin-on-behalf-of-another-account case
    # affected_user exists for, so ?affecting=<destination> surfaces
    # this grant even though the destination user never acted themselves.
    enqueue(
        $c->app->pg->db, actor_email => $email, affected_user => $destination,
        jti => $c->stash('current_jti'), action => 'mail_alias.create',
        resource_type => 'mail_alias', resource_id => $source_pattern, source_service => 'homelab-domain-admin',
        ip_address => $c->tx->remote_address, user_agent => $c->req->headers->user_agent,
        detail => { destination => $destination, send_enabled => ($send_enabled ? \1 : \0) },
    );
    return $c->render(json => $row, status => 201);
}

# PATCH /internal/v1/domains/mail-aliases/:source_pattern {send_enabled}
# The suspend/restore toggle -- deliberately does NOT touch `active`
# (inbound routing), see README.md for why this has to be a separate
# flag from the one governing whether the alias exists at all.
sub update ($c) {
    my $email = $c->authenticated_email or return;
    my $body = $c->req->json // {};
    return $c->render(json => { error => 'send_enabled is required' }, status => 400)
        unless exists $body->{send_enabled};

    my $send_enabled = $body->{send_enabled} ? 1 : 0;
    my $row = $c->app->pg->db->query(
        'UPDATE domainadmin.mail_aliases SET send_enabled = ?, updated_at = NOW() WHERE source_pattern = ? RETURNING *',
        $send_enabled, $c->stash('source_pattern'),
    )->hash;
    return $c->render(json => { error => 'not found' }, status => 404) unless $row;
    enqueue(
        $c->app->pg->db, actor_email => $email, affected_user => $row->{destination},
        jti => $c->stash('current_jti'),
        action => ($send_enabled ? 'mail_alias.enable_send' : 'mail_alias.disable_send'),
        resource_type => 'mail_alias', resource_id => $c->stash('source_pattern'),
        source_service => 'homelab-domain-admin', ip_address => $c->tx->remote_address,
        user_agent => $c->req->headers->user_agent,
    );
    return $c->render(json => $row);
}

# DELETE /internal/v1/domains/mail-aliases/:source_pattern -- full
# revocation (stops both inbound routing and outbound authorization).
# Use the PATCH toggle above instead for a temporary suspension.
sub delete_entry ($c) {
    my $email = $c->authenticated_email or return;
    my $row = $c->app->pg->db->query(
        'DELETE FROM domainadmin.mail_aliases WHERE source_pattern = ? RETURNING *',
        $c->stash('source_pattern'),
    )->hash;
    return $c->render(json => { error => 'not found' }, status => 404) unless $row;
    enqueue(
        $c->app->pg->db, actor_email => $email, affected_user => $row->{destination},
        jti => $c->stash('current_jti'), action => 'mail_alias.remove',
        resource_type => 'mail_alias', resource_id => $c->stash('source_pattern'),
        source_service => 'homelab-domain-admin', ip_address => $c->tx->remote_address,
        user_agent => $c->req->headers->user_agent,
    );
    return $c->render(json => { ok => \1 });
}

# GET /internal/v1/domains/mail-aliases/mine -- self-service, JWT-auth
# only (authenticated_email_any, no site_admin requirement -- the one
# exception in this controller/service, see App.pm). Returns what the
# CALLER (never anyone else) is authorized to send as and receive at,
# split into `send` (active AND send_enabled) and `receive_only`
# (active but send_enabled=false -- e.g. suspended for non-payment) so
# a user can see WHY a send might be rejected, not just that it was.
# The caller's own address is always included in send.addresses --
# reaching this endpoint at all already proves it's a real, active
# api.users row.
sub mine ($c) {
    my $email = $c->authenticated_email_any or return;

    my $send_rows = $c->app->pg->db->query(
        q{SELECT source_pattern FROM domainadmin.mail_aliases
          WHERE destination = ? AND active = true AND send_enabled = true ORDER BY source_pattern},
        $email,
    )->hashes->to_array;
    my $receive_only_rows = $c->app->pg->db->query(
        q{SELECT source_pattern FROM domainadmin.mail_aliases
          WHERE destination = ? AND active = true AND send_enabled = false ORDER BY source_pattern},
        $email,
    )->hashes->to_array;

    my $send = _split_patterns($send_rows);
    unshift @{ $send->{addresses} }, $email;
    # The login address is always addable, but a legacy self-identity alias
    # row (X@d -> X@d) also lands it in the list, so it showed twice. De-dupe,
    # keeping first-seen order (post-cutover #75: spotted in the mail tab).
    my %seen;
    @{ $send->{addresses} } = grep { defined && !$seen{$_}++ } @{ $send->{addresses} };
    my $receive_only = _split_patterns($receive_only_rows);

    return $c->render(json => { send => $send, receive_only => $receive_only });
}

# ===== Domain catch-all routing ("all mail for a domain -> one mailbox") =====
# A catch-all IS just a mail_aliases row with source_pattern='@<domain>'
# (Postfix's virtual_alias_maps resolves it natively via its exact-then-
# @domain fallback -- no app-side wildcard). These handlers wrap that with
# the INBOUND-forwarding semantics the send-as create() path above does NOT
# provide: the backing domainadmin.domains row must be mail_enabled=true (the
# SOLE Postfix acceptance gate -- there is no virtual_alias_domains in this
# deployment), whereas create() deliberately sets it false for send-as-only
# domains. Destination existence (a real, active api.users mailbox) is
# validated in the accountmanage BFF before it calls these -- this service's
# DB role has no grant on the api schema, by design.

# GET /internal/v1/domains/catch-alls -- every managed domain + its current
# catch-all destination (null if none) + whether inbound mail is enabled.
# Drives the admin "search a domain" + "view all domains" (bulk) UI.
sub list_catchalls ($c) {
    $c->authenticated_email_with_capability('domains.catchall') or return;
    my $rows = $c->app->pg->db->query(
        q{SELECT d.domain_name AS domain, d.mail_enabled, d.active,
                 a.destination, a.active AS catchall_active, a.send_enabled,
                 EXISTS (SELECT 1 FROM domainadmin.dkim_selectors s
                          WHERE s.domain_id = d.id AND s.state = 'active') AS has_dkim
            FROM domainadmin.domains d
            LEFT JOIN domainadmin.mail_aliases a
              ON a.source_pattern = '@' || d.domain_name
           ORDER BY d.domain_name}
    )->hashes->to_array;
    return $c->render(json => $rows);
}

# GET /internal/v1/domains/:domain/catch-all -- one domain's catch-all.
sub get_catchall ($c) {
    $c->authenticated_email_with_capability('domains.catchall') or return;
    my $domain = $c->stash('domain');
    my $row = $c->app->pg->db->query(
        q{SELECT d.domain_name AS domain, d.mail_enabled, d.active,
                 a.destination, a.active AS catchall_active
            FROM domainadmin.domains d
            LEFT JOIN domainadmin.mail_aliases a
              ON a.source_pattern = '@' || d.domain_name
           WHERE d.domain_name = ?}, $domain,
    )->hash;
    return $c->render(json => { %$row, managed => \1 }) if $row;
    # Unmanaged domain -- report it so the UI can still offer to set (which
    # creates + mail-enables it). destination null => "no catch-all".
    return $c->render(json => { domain => $domain, managed => \0, mail_enabled => \0, active => \0, destination => undef });
}

# PUT /internal/v1/domains/:domain/catch-all {destination}
# Upserts the '@domain' catch-all AND ensures the domain accepts inbound mail.
sub set_catchall ($c) {
    my $email = $c->authenticated_email_with_capability('domains.catchall') or return;
    my $domain = $c->stash('domain');
    my $body = $c->req->json // {};
    my $destination = $body->{destination};
    return $c->render(json => { error => 'destination is required (a real mailbox, e.g. user@base-domain)' }, status => 400)
        unless $destination && $destination =~ /\@/;
    my ($dest_domain) = $destination =~ /\@(.+)$/;
    # A catch-all whose destination is at the SAME domain always loops: the
    # rewritten target re-matches the '@domain' catch-all and is rewritten
    # again. Refuse it (unlike an exact alias, which Postfix stops on identity).
    return $c->render(json => { error => 'destination must not be at the same domain as the catch-all (it would loop)' }, status => 400)
        if lc($dest_domain // '') eq lc($domain);
    # Loop guard: refuse a destination that is itself an active alias source.
    my $dest_is_source = $c->app->pg->db->query(
        'SELECT 1 FROM domainadmin.mail_aliases WHERE source_pattern = ? AND active = true LIMIT 1', $destination,
    )->hash;
    return $c->render(json => { error => 'destination is itself a mail-alias source (it would loop)' }, status => 409)
        if $dest_is_source;

    my $source_pattern = '@' . $domain;
    # Ensure the domain is managed + mail-accepting (the inbound gate). New
    # domains are created dns_managed=false: a catch-all/forward domain's MX
    # is pointed here externally, so we do NOT auto-create a PowerDNS zone for
    # a domain we may not host DNS for (unlike the send-as create() path).
    my $existing = $c->app->pg->db->query('SELECT id FROM domainadmin.domains WHERE domain_name = ?', $domain)->hash;
    if ($existing) {
        $c->app->pg->db->query('UPDATE domainadmin.domains SET mail_enabled = true, active = true, updated_at = NOW() WHERE domain_name = ?', $domain);
    } else {
        $c->app->pg->db->query(
            'INSERT INTO domainadmin.domains (domain_name, mail_enabled, dns_managed, active, created_by) VALUES (?, true, false, true, ?)',
            $domain, $email);
    }
    # Whether this catch-all may SEND AS <anyone>@<domain> (domain-wide
    # send-as). A catch-all is historically receive-only (send_enabled=false);
    # this makes it settable. Done ATOMICALLY in the upsert (no read-then-write,
    # so a concurrent change can't be lost):
    #  * explicit in the body -> set it (INSERT value + ON CONFLICT SET).
    #  * omitted (bulk/CLI)   -> PRESERVE the existing row's value (ON CONFLICT
    #    leaves send_enabled untouched; a brand-new row defaults to false), so
    #    a plain destination change never silently toggles send.
    my ($row, $send_enabled);
    if (exists $body->{send_enabled}) {
        $send_enabled = $body->{send_enabled} ? 1 : 0;
        $row = $c->app->pg->db->query(
            q{INSERT INTO domainadmin.mail_aliases (source_pattern, destination, active, send_enabled, created_by)
              VALUES (?, ?, true, ?, ?)
              ON CONFLICT (source_pattern) DO UPDATE
                  SET destination = EXCLUDED.destination, active = true,
                      send_enabled = EXCLUDED.send_enabled, updated_at = NOW()
              RETURNING *}, $source_pattern, $destination, $send_enabled, $email,
        )->hash;
    } else {
        $row = $c->app->pg->db->query(
            q{INSERT INTO domainadmin.mail_aliases (source_pattern, destination, active, send_enabled, created_by)
              VALUES (?, ?, true, false, ?)
              ON CONFLICT (source_pattern) DO UPDATE
                  SET destination = EXCLUDED.destination, active = true, updated_at = NOW()
              RETURNING *}, $source_pattern, $destination, $email,
        )->hash;
        $send_enabled = ($row && $row->{send_enabled}) ? 1 : 0;
    }
    enqueue(
        $c->app->pg->db, actor_email => $email, affected_user => $destination,
        jti => $c->stash('current_jti'), action => 'mail_alias.set_catchall',
        resource_type => 'mail_alias', resource_id => $source_pattern, source_service => 'homelab-domain-admin',
        ip_address => $c->tx->remote_address, user_agent => $c->req->headers->user_agent,
        detail => { domain => $domain, destination => $destination, send_enabled => ($send_enabled ? \1 : \0) },
    );
    return $c->render(json => {
        ok => \1, domain => $domain, destination => $destination,
        mail_enabled => \1, send_enabled => ($send_enabled ? \1 : \0),
    });
}

# GET /internal/v1/domains/personal-domain/mine
# The authenticated caller's own personal masking domain, for myaccount to show
# them (it may differ from their username after cleaning/de-dup; #75).
sub personal_domain_mine ($c) {
    my $email = $c->authenticated_email_any or return;
    my $row = $c->app->pg->db->query(
        q{SELECT domain_name FROM domainadmin.domains
           WHERE kind = 'personal' AND owner_email = ? AND active = TRUE
           ORDER BY id LIMIT 1}, $email,
    )->hash;
    return $c->render(json => { domain => ($row ? $row->{domain_name} : undef) });
}

# POST /internal/v1/domains/personal-domain {username}
# system_agent-only. Idempotently ensure a personal masking domain for a user:
# <label>.mailmasker.org, catch-all -> <username>@<base>, same blocking rules as
# any masking domain (post-cutover #75). <label> is derived from the username
# (MaskLabel) and de-duped with an integer. dns_managed=false: delivery rides
# the single wildcard MX/SPF on the base zone, so there is no per-user DNS and
# no pdns restart. The postfix maps are live SQL, so no restart at all. The
# unique index on (owner_email) WHERE kind='personal' guarantees one per user.
sub ensure_personal_domain ($c) {
    $c->authenticated_system_agent or return;
    my $body = $c->req->json // {};
    my $username = $body->{username};
    return $c->render(json => { error => 'username is required' }, status => 400)
        unless defined $username && length $username;

    my $base = $c->app->config->{personal_domain}{base} // 'mailmasker.org';
    my $destination = "$username\@$base";
    my $db = $c->app->pg->db;

    # Already provisioned? invite calls this on every acceptance; the backfill
    # calls it for everyone -- it must be a cheap no-op the second time.
    my $existing = $db->query(
        q{SELECT domain_name FROM domainadmin.domains
           WHERE kind = 'personal' AND owner_email = ? AND active = TRUE
           ORDER BY id LIMIT 1}, $destination,
    )->hash;
    if ($existing) {
        return $c->render(json => { ok => \1, domain => $existing->{domain_name},
            destination => $destination, created => \0 });
    }

    # First free, non-reserved label; the DB existence check is pick_label's cb.
    my $taken = sub {
        my ($label) = @_;
        return $db->query('SELECT 1 FROM domainadmin.domains WHERE domain_name = ? LIMIT 1',
            "$label.$base")->hash ? 1 : 0;
    };
    my $label = pick_label($username, $taken);
    my $domain_name    = "$label.$base";
    my $source_pattern = '@' . $domain_name;

    my $created = 1;
    my $ok = eval {
        my $tx = $db->begin;
        $db->query(
            q{INSERT INTO domainadmin.domains
                (domain_name, mail_enabled, dns_managed, active, kind, owner_email, created_by)
              VALUES (?, TRUE, FALSE, TRUE, 'personal', ?, 'system:personal-domain')},
            $domain_name, $destination);
        $db->query(
            q{INSERT INTO domainadmin.mail_aliases
                (source_pattern, destination, active, send_enabled, created_by)
              VALUES (?, ?, TRUE, TRUE, 'system:personal-domain')
              ON CONFLICT (source_pattern) DO NOTHING}, $source_pattern, $destination);
        $tx->commit;
        1;
    };
    unless ($ok) {
        # Lost a race (the unique owner index, or domain_name) -- the other
        # caller provisioned it; report theirs rather than erroring.
        $created = 0;
        my $row = $db->query(
            q{SELECT domain_name FROM domainadmin.domains
               WHERE kind = 'personal' AND owner_email = ? AND active = TRUE
               ORDER BY id LIMIT 1}, $destination,
        )->hash;
        return $c->render(json => { error => "could not provision personal domain: $@" }, status => 500)
            unless $row;
        $domain_name = $row->{domain_name};
    }

    if ($created) {
        enqueue($db, actor_email => 'system:personal-domain', affected_user => $destination,
            jti => $c->stash('current_jti'), action => 'domain.ensure_personal',
            resource_type => 'domain', resource_id => $domain_name, source_service => 'homelab-domain-admin',
            ip_address => $c->tx->remote_address, user_agent => $c->req->headers->user_agent,
            detail => { domain => $domain_name, destination => $destination });
    }

    return $c->render(json => { ok => \1, domain => $domain_name,
        destination => $destination, created => ($created ? \1 : \0) });
}

# DELETE /internal/v1/domains/:domain/catch-all -- remove the catch-all
# (leaves the domain row + mail_enabled as-is; disable mail separately if
# the whole domain should stop accepting).
sub clear_catchall ($c) {
    my $email = $c->authenticated_email_with_capability('domains.catchall') or return;
    my $domain = $c->stash('domain');
    my $row = $c->app->pg->db->query(
        'DELETE FROM domainadmin.mail_aliases WHERE source_pattern = ? RETURNING *', '@' . $domain,
    )->hash;
    return $c->render(json => { error => 'no catch-all set for this domain' }, status => 404) unless $row;
    enqueue(
        $c->app->pg->db, actor_email => $email, affected_user => $row->{destination},
        jti => $c->stash('current_jti'), action => 'mail_alias.clear_catchall',
        resource_type => 'mail_alias', resource_id => '@' . $domain, source_service => 'homelab-domain-admin',
        ip_address => $c->tx->remote_address, user_agent => $c->req->headers->user_agent,
    );
    return $c->render(json => { ok => \1, domain => $domain });
}

# Splits a list of {source_pattern => ...} rows into {addresses =>
# [...], domains => [...]} -- a catch-all row ('@forge.name') becomes a
# domain entry, anything else (an exact address) becomes an address
# entry.
sub _split_patterns ($rows) {
    my (@addresses, @domains);
    for my $row (@$rows) {
        my $pattern = $row->{source_pattern};
        if ($pattern =~ /^\@/) {
            push @domains, $pattern;
        } else {
            push @addresses, $pattern;
        }
    }
    return { addresses => \@addresses, domains => \@domains };
}

1;
