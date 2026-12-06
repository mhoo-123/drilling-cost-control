# Drilling Cost Control

A web app for tracking drilling time and cost across the whole well life cycle. It covers:

- contract rates
- AFEs built from the depth-time plan
- daily drilling report (DDR) cost sheets
- MONOVA DDR import (time and consumption)
- a campaign dashboard with an S-curve and a Gantt chart

## How it is put together

| Part | Where |
|---|---|
| App, one static page | `index.html`, plus `supabase.js` (supabase-js 2.45.4 UMD, MIT) |
| Database | Supabase project `monova-staging`, schema `cost` (`supabase/001_cost_schema.sql`) |
| Sign-in | Supabase Auth with email and password |
| MONOVA export script (runs inside the company network) | `monova-connector/` |
| Page source | `src/template.html` |

The browser never reads the tables directly. It calls a set of `public.cost_*` functions, and each one checks the caller's role in `cost.members`. The `cost` schema has row-level security on, with no table grants for `anon` or `authenticated`.

## Roles

There are three roles:
- **viewer:** can read everything.
- **engineer:** can also enter reports, AFEs, rates and imports.
- **admin:** can also manage the team on the Users tab.

The first person to sign in can claim admin. After that, the admin adds people by email, but only once they have created an account.

## Saving

**Save** writes the whole data set in one transaction. If someone else saved after you loaded, the save is refused and you are asked to reload, so nobody silently overwrites another person's work. Every save is recorded in `cost.audit_log`.

## Prices

Each daily report cost line keeps the contract rate in force when it was entered, so changing a rate on the rate card only affects new reports, MONOVA imports and AFEs that are still open. Once an AFE is approved, lock it on the AFE tab: its rates and plan are then fixed until someone starts a revision (supplement), and each locked version is kept with its date, author and total.

Database changes after the first install are in numbered files in `supabase/`. Run each one once in the Supabase SQL editor, in order. `001_cost_schema.sql` already includes them for a new install.

## Rebuilding the page

1. Edit `src/template.html`.
2. Replace `__CFG__` with `{"url": ..., "key": <anon key>, "lib": "supabase.js"}` and `__STATE__` with an empty data set.
3. Save the result as `index.html` in the repository root.

The build script is kept privately, because it holds company cost data.

No company data is kept in this repository. Data lives in Supabase, behind sign-in.
