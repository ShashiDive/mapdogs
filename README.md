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
| `api/maps-link.js` | Small Vercel function that works out the spot in a Google Maps link (Google Maps addresses only) |
| `api/_lib/openlocationcode.js` | Google's Open Location Code library (Apache 2.0), for Plus Codes in links |
| `vercel.json` | Hosting settings |
| `database/01_setup.sql` | Run once in Supabase to create the database |
| `database/02_map.sql` | Run once in Supabase to add the public map and leaderboard |
| `database/03_admin.sql` | Run once in Supabase to add the admin pages |
| `database/04_details.sql` | Run once in Supabase to add sighting details in My contributions |
| `database/05_location.sql` | Run once in Supabase for the interim location step (December 2026) |
| `database/06_location_review.sql` | Run once in Supabase for the location step spec (29 December 2026) |

The site's address is https://www.mapdogs.in. `mapdogs.in` and the old `mapdogs.vercel.app` both redirect to it.

The public map can be shared directly with a link ending in `#map`.

No build step: Vercel serves these files as they are, and runs `api/maps-link.js` as a function.

## Location step (29 December 2026)

Photos taken in the app with the camera confirm a pin at the phone's live
location. For everything else, the location screen shows the photo's own
GPS as a pin. If the photo has no GPS, it shows a Google Maps link box. A
description box is always shown. The contributor needs a confirmed pin, a
description, or both. Every new sighting's location needs review; an admin
approves it (setting it to confirmed), and can move or place the pin. Only
confirmed locations appear on the public map. Photos are redrawn before
upload, so no EXIF data is ever served.

## Safety

- `config.js` holds only the **publishable** key, which is designed to be public.
  Never put the **secret** key anywhere in this repository.
- Photos are private in Supabase Storage. A parent screens every submission before
  anyone else can see it.
