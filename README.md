# Mapdogs

A mobile website for photographing Pune's street dogs, so each dog gets its own ID
(PUN-0001, PUN-0002, ...) and volunteers can track which dogs are sterilised,
vaccinated or need help. A school project, Phase 1.

## What's here

| File | What it does |
| --- | --- |
| `index.html` | The page shell |
| `app.js` | Every screen of the contributor flow |
| `strings.js` | All the words on screen, ready for Marathi and Hindi |
| `photo.js` | Resizes photos, reads photo GPS, gets live location |
| `api.js` | Talks to Supabase |
| `styles.css` | Look and layout |
| `config.js` | Your Supabase Project URL and publishable key |
| `admin.html`, `admin.js` | Admin pages for the Screener and Reviewer, at `/admin` |
| `zip.js` | Builds the export ZIP file |
| `mapslink.js` | Reads Google Maps links pasted in the location step |
| `api/maps-link.js` | Small Vercel function that works out the spot in a Google Maps short link (Google Maps addresses only) |
| `vercel.json` | Hosting settings |
| `database/01_setup.sql` | Run once in Supabase to create the database |
| `database/02_map.sql` | Run once in Supabase to add the public map and leaderboard |
| `database/03_admin.sql` | Run once in Supabase to add the admin pages |
| `database/04_details.sql` | Run once in Supabase to add sighting details in My contributions |
| `database/05_location.sql` | Run once in Supabase for the interim location step (December 2026) |

The site's address is https://www.mapdogs.in. `mapdogs.in` and the old `mapdogs.vercel.app` both redirect to it.

The public map can be shared directly with a link ending in `#map`.

No build step: Vercel serves these files as they are, and runs `api/maps-link.js` as a function.

## Interim location step (December 2026)

Until the cause of wrong pins is found, the location step works like this
(requirements FR-56 to FR-64, Appendix A): camera photos confirm a pin at the
phone's live location; photos from the library ask for a Google Maps link and/or
a description. Described sightings stay off the map until the Reviewer places
their pin. These changes may be reversed once the root cause is known.

## Safety

- `config.js` holds only the **publishable** key, which is designed to be public.
  Never put the **secret** key anywhere in this repository.
- Photos are private in Supabase Storage. A parent screens every submission before
  anyone else can see it.
