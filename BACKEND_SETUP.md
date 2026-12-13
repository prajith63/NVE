# NVE backend foundation

NVE is a **Free Fire-only** community tournament platform for Vidyaranyapura, Bengaluru. The existing single-file frontend is being preserved and upgraded incrementally.

## Branch safety

- Production branch: `main` (not modified by this work).
- Development branch: `development`.
- Deploy a preview from `development`; merge only after the end-to-end checks in this document pass.

## Backend choice

Supabase is the proposed backend:
- Auth: Google OAuth and email/password.
- Postgres: tournament, team, registration, payment-review, match and leaderboard records.
- Storage: private payment screenshot bucket.
- Row Level Security: enabled in the initial migration.
- Server-side functions / trusted admin workflow: privileged approvals, result publishing, schedule automation and notifications.

No Supabase project has been connected or provisioned in this repository yet. The SQL migration is a deployable starting point, not a claim that a live backend already exists.

## Files

- `supabase/migrations/202612110001_nve_core.sql`: core schema, RLS, atomic slot reservation and room-access function.
- `index.html`: existing frontend; integration will be done in follow-up commits after backend credentials and project URL are available.

## Apply the migration

1. Create a Supabase project in the appropriate region.
2. Open SQL Editor and run the migration file, or use the Supabase CLI.
3. Enable Google provider in Authentication and configure its redirect URLs for the production and preview domains.
4. Keep the Supabase service-role key only in trusted server-side secrets. Never place it in `index.html`.
5. Create a private Storage bucket named `payment-proofs`. Use per-user paths and storage policies so a player can upload/read only their own proof; admins can review proofs. Do not make this bucket public.
6. Add the first admin deliberately by inserting the authenticated user's UUID into `public.admin_users` from the SQL editor. Never expose admin promotion in the public client.

## Tournament rules represented

- Game is constrained to `free_fire`; BGMI, PUBG and other games are not valid tournament records.
- Formats: Solo BR (1), Duo BR (2), Squad BR (4), and CS (team size configurable).
- Entry fee defaults to ₹49 and is editable per tournament.
- `max_entries` counts tournament entries/teams, not individual player rows.
- Each participant has an individual registration row and payment record.
- Slot creation is serialized by locking the tournament row in `nve_create_entry`, preventing concurrent overbooking.
- A slot is held while a team is being formed or payment is under review. Admin rejection/cancellation must explicitly release it through a trusted workflow.
- Public match metadata is separate from room ID/password. Players must use `nve_get_room_details`; never query or expose `match_secrets` from the browser.
- Payment proof is never auto-approved. Admin review is required.

## Important next implementation steps

1. Connect a real Supabase project and configure environment variables/secrets.
2. Add the auth/profile flow to the existing frontend without replacing its visual design.
3. Implement secure team invitation acceptance and enforce exact team size before payment/approval.
4. Add server-side payment submission with private screenshot upload and UTR uniqueness checks.
5. Add admin-only workflows for review, tournament control, room publication, results and audit logs.
6. Add a scheduled, idempotent IST workflow: first session at 5:00 PM; open session two only after session one is marked completed; close registration at each tournament's configured cutoff or when capacity is reached.
7. Run the complete test plan before merging to `main`.

## Deployment configuration still required

- `SUPABASE_URL`
- `SUPABASE_ANON_KEY` (safe for browser use when RLS is correctly configured)
- Google OAuth client configuration in Supabase
- Trusted server-side secret for service-role operations (never expose it in the frontend)
- Email provider settings if email notifications are enabled

## Security and test checklist

- [ ] Anonymous users cannot read player profiles, payment records, invitations or room secrets.
- [ ] Players can read/update only their own profile and read only their own registrations/payments/notifications.
- [ ] No client can approve a payment, change a result, publish room credentials or grant admin access.
- [ ] Concurrent registration requests cannot exceed `max_entries`.
- [ ] Duplicate player registration and duplicate UTR are rejected.
- [ ] Invalid team size cannot be approved.
- [ ] Payment screenshots stay in private storage.
- [ ] Room ID/password are returned only to approved, paid participants after publication.
- [ ] Cutoff and full-capacity closure are enforced server-side.
- [ ] Session two waits for an explicit completed state on session one.
- [ ] Result and leaderboard changes are not public until admin confirmation.
