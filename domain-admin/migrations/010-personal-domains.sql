-- post-cutover #75: per-user masking domains (<label>.mailmasker.org).
--
-- `kind` lets admin lists filter the (potentially hundreds of) personal
-- domains from the handful of standard ones. `owner_email` is the user's real
-- mailbox the domain forwards into, and the source of truth for "does this user
-- already have a personal domain" -- the unique partial index makes the
-- provisioning route idempotent and race-safe (exactly one personal domain per
-- user, enforced by the database, not just by an application check).

ALTER TABLE domainadmin.domains
    ADD COLUMN IF NOT EXISTS kind        TEXT NOT NULL DEFAULT 'standard',
    ADD COLUMN IF NOT EXISTS owner_email TEXT;

-- One personal domain per owner mailbox.
CREATE UNIQUE INDEX IF NOT EXISTS uq_domains_personal_owner
    ON domainadmin.domains(owner_email) WHERE kind = 'personal';
