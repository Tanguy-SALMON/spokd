# Spokd

One hub, many spokes: several Macs share the long calculations and the pages of Backtestd.

A V program with its own git repository, like Tradecore, built on the principles of [cote](https://github.com/dashersw/cote) (MIT).

Status, 2026-12-23: being built. What it does, how it works and the plan: [SPOKD.md](SPOKD.md).

Add a spoke Mac: copy the program to it and run `./spokd install [--hub address] [--name name]` once, as its normal user; it starts
with the Mac, again when it stops, and keeps the Mac awake on the power adapter ([SPOKD.md](SPOKD.md) section 1).

On the main Mac: `spokd install hub [--config path]` once, as its normal user, in the folder of the app; the hub then runs as a service
of that user (a LaunchAgent: from the login on, again when it stops) instead of in a terminal ([SPOKD.md](SPOKD.md) section 1, "The hub
as a service"). One Mac has one of the two installs.
