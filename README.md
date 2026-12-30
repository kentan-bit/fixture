# Court Manager (website with accounts, sessions and sharing)

A volleyball fixture planner. Each club registers, gets its own players and sessions, and a **superadmin**
decides who may look at (or edit) whose sessions. Data lives in your Supabase project.

```
index.html          the whole website (open it from any static host)
config.js           your Supabase URL + anon key (you fill this in)
supabase/schema.sql the database: tables, security rules, helper functions
```

## How it works

| Who | Can do |
|---|---|
| **Admin** (e.g. Sportsvalley, Squadsport) | Registers, waits for approval. Then has its **own players list** and **any number of sessions** (e.g. “Funplay”, “Social night”). Each session has a name, a date, who is here, the settings, and its fixture — all saved automatically. Switch between sessions from the picker at the top. “Count this session” adds 1 to each player’s Sessions total. |
| **Superadmin** | Everything an admin can do, plus the **Admin** tab: approve or deactivate people, make someone a superadmin, and decide **who can see whose sessions**. |

**Sharing is one-way.** Each line in the Admin tab reads like a sentence:
“*Squadsport* can *view* the sessions of *Sportsvalley*”. That does **not** let Sportsvalley see Squadsport’s sessions —
you would need a second line for that. “view” = open, read and export. “view and edit” = also move/rename players in the fixture
and shuffle it. Only the owner can rename, re-date, count or delete a session, and **players lists are never shared**.

The rules are enforced inside the database (row-level security), not just hidden in the page, so they hold
even if someone pokes at the API directly.

The superadmin does not automatically see other clubs’ sessions — they manage access. (A superadmin could grant
themselves access, which is visible in the access list.)

## Setup (about 10 minutes)

1. **Create a Supabase project** (free tier is fine) at supabase.com.
2. **Run the database script.** Dashboard → *SQL Editor* → *New query* → paste all of `supabase/schema.sql` → *Run*.
   It is safe to run again.
   - If you used the earlier single-admin version: the script will stop and tell you. Remove the four slashes at the
     start of the `drop` lines at the top (this deletes the old test data), then run it again.
3. **Authentication settings** (Dashboard → *Authentication*):
   - Leave **sign-ups enabled** — clubs register themselves. (Nobody can use the site until a superadmin approves them.)
   - *Providers → Email*: either keep **Confirm email** on (people confirm via an email link, then wait for approval),
     or turn it off for a quicker start.
4. **Fill in `config.js`**: *Project Settings → API* → copy the **Project URL** and the **anon / public** key into it.
   Never put the `service_role` key anywhere in these files.
5. **Upload the folder** to any static host (Netlify, Cloudflare Pages, GitHub Pages, …).
   Add your site address under *Authentication → URL Configuration → Site URL* so confirmation emails link back to it.
6. **Make yourself the first superadmin.** Open your site, press **Register**, create your own account.
   You will see “Waiting for approval”. Now run this once in the SQL Editor (use your email):

   ```sql
   update public.profiles set role = 'superadmin', approved = true where email = 'you@example.com';
   ```

   Press **Check again** on the site. You now have the **Admin** tab. Everyone after you registers on the site and
   is approved from that tab — no more SQL.

## Day to day

- **Approve a club:** Admin tab → *People* → **Approve**. **Deactivate** locks someone out without deleting their data;
  **Approve** brings them back.
- **Let Squadsport see Sportsvalley’s sessions:** Admin tab → *Give access* → Who: Squadsport · Can: view · Sessions of: Sportsvalley.
  Change *view* to *view and edit* in the list whenever you like, or **Remove** it.
- **A club’s routine:** *＋ New session* (name + date; optionally copy the players and settings from the current one) →
  paste or tick players → *Generate fixture* → adjust by dragging → *Count this session* once it is final.
  Switching sessions at any time brings back that session’s saved fixture.
- If two people edit the same session at the same moment, the second save is refused and the page reloads the
  latest version, so nothing is silently overwritten.

## Try it without Supabase

Leave `config.js` blank and open `index.html`. It runs in **Offline mode**: one user, no sign-in, no Admin tab,
everything saved in that browser only. Handy for a trial; use Supabase for real use.

## Notes

- Exports (Excel, image, print/PDF) keep the layout of 10 games per page, and now carry the session name and date.
- The page loads supabase-js from jsDelivr (pinned version) plus html2canvas and SheetJS from cdnjs.
