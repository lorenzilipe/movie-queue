# Movie night

A shared movie queue for the house. Everyone ranks their own picks; turns rotate; one veto per person per week.

- Hosting: GitHub Pages (this repo, `index.html`)
- Data: Supabase project `movie-queue` (all writes go through database functions that check each phone's secret key)
- Movies and posters: TMDB. This product uses the TMDB API but is not endorsed or certified by TMDB.
