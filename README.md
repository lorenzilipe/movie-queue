# 4001 Movie Night

A shared movie queue for the house: everyone keeps a ranked list, and tonight's movie is the top pick of whoever is first in the turn line.

**Live app:** https://lorenzilipe.github.io/movie-queue/

- **Hosting:** GitHub Pages, served as a plain static site from the repo root on `main` (`.nojekyll`, no build step).
- **Data:** [Supabase](https://supabase.com) Postgres (project `movie-queue`). Schema and functions are in [`supabase/schema.sql`](supabase/schema.sql).
- **Movies:** search and posters come from [TMDB](https://www.themoviedb.org). This product uses the TMDB API but is not endorsed or certified by TMDB.

## How it works

- **Lists.** Each person has an unlimited ranked list. Only the owner can add, reorder or remove movies on it. Everyone can see every list.
- **Turn line.** Tonight's movie is the #1 of the first person in line who has an unwatched movie. When a movie is watched (tonight's or any other), its owner goes to the back of the line. The person whose turn it is can skip.
- **Veto.** One per person per rolling 7 days, only on tonight's movie and never your own. It drops the movie one spot on its owner's list until the next watch. Undo within 15 minutes.
- **Reactions.** Eight emoji, one per person per movie. Social only.
- **No sign-in.** Each browser makes a random secret (`mq_secret` in localStorage) and links it to a name. The same name can be linked on several devices. Felipe is the admin.

### Code layout

- `index.html` is the whole front end: HTML, CSS and vanilla JS in one file, no libraries. It calls Supabase RPC functions directly with `fetch` (no Supabase JS client) and polls `get_state` every 10 seconds while the tab is visible.
- `supabase/schema.sql` is the database. All tables are locked (RLS on, no policies, no client grants). The page can only call the `SECURITY DEFINER` functions, which check the device secret.
- Whose turn it is is computed twice: `derive()` in `index.html` (for display) and `_current_turn()` in SQL (to authorize skips). Keep them in sync.
- The Supabase URL, publishable key and TMDB key in `index.html` are public on purpose. The tables can't be reached with them.

## Deploying

- **Front end:** push to `main`. GitHub Pages rebuilds in about a minute. Refresh the page if the old version still shows.
- **Database:** apply changes to Supabase as a migration, then update `supabase/schema.sql` to match. To recreate the database on a new project, run `schema.sql` once in the Supabase SQL editor, add rows to `people`, and point `SB` / `SB_KEY` in `index.html` at the new project.
- **Keep-alive:** free Supabase projects pause after a week of low activity (one request every 3 days was not enough). [`.github/workflows/supabase-keepalive.yml`](.github/workflows/supabase-keepalive.yml) calls `get_state` 3 times every 4 hours. Supabase publishes no exact threshold, so only a paid plan is guaranteed not to pause. If it does pause, restore it from the Supabase dashboard; the data is kept. You can also run it by hand from the Actions tab. GitHub turns off scheduled workflows after 60 days with no commits, so re-enable it there if it stops.
