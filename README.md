# RepRival

Workout counter and private leaderboard for friends and coworkers. Installable web app, no build step.

- `index.html`: the whole app
- `vendor/`: styles and libraries, served from here so the app opens offline
- `sw.js`: offline support. Bump the version in `CACHE` whenever files change.
- `supabase_setup.sql`: the database, already applied to the Supabase project named "Meal planner"

- `supabase/functions/reprival-push/`: the notification sender (a Supabase Edge Function, already deployed). It makes its own signing key on first use and keeps it in the database.

## Hosting
GitHub Pages: Settings > Pages > Deploy from a branch > `main`, `/ (root)`.

## Security
The key in `index.html` is a publishable key and is meant to be public. It can only call the `rr_*`
functions, and each one checks the player's own secret key. Never put a Supabase secret or service_role
key in this repo.

"Verified" is an honest-effort badge worked out on the phone. It is not proof against someone determined to cheat.

## Styles
If you add new Tailwind classes, rebuild `vendor/app.css` with Tailwind 3.4.17 (font sizes xs = 14px/20px, sm = 15px/21px).
