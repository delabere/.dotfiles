---
name: browsing
description: "Use whenever a task needs a web page: looking something up, checking prices, a screenshot, filling in a form, logging in, or anything on Jack's own accounts or home network. Says when a quick outside service (thum.io) is fine and when to use brain's own Chromium (browser_exec)."
version: 1.0.0
author: Jack
license: MIT
metadata:
  hermes:
    tags: [browser, web, screenshot, research, forms, privacy]
---

# Browsing: quick outside, private at home

Two ways to look at the web. Pick by what the task is, without asking Jack.

## Quick and public: thum.io (and plain fetches)

Use it as much as you can for:
- research, comparisons, reading public pages;
- checking prices and availability (Amazon, shops, listings);
- a screenshot of a public page.

It's fast and costs brain nothing.

## Brain's own Chromium: `browser_exec`

The local browser on brain (NixOS's Chromium, run by Hermes). Use it for:
- **anything with Jack's personal data**: his accounts, orders, bookings,
  bills, messages, documents; any page behind a login;
- **anything internal**: Home Assistant, the Wand hub, brain's own services,
  anything on the home network or a private address;
- **long or interactive jobs**: filling in a form with Jack, multi-step flows,
  clicking through a site, anything that keeps a session open;
- any URL with a token, key or personal detail in it.

Never send those to thum.io or any other outside service: not the URL, not
the page, not a screenshot of it.

## On Jack's accounts

- Don't type Jack's passwords or one-time codes. If a site needs signing in,
  ask Jack to sign in himself (or use a session he's already signed into in
  the local browser's profile).
- Don't submit, pay, book, send or delete anything without Jack saying yes
  to that specific thing first. Show him what you're about to submit.

## Tidy up

Close the local browser when the job's done: brain is short on memory.
