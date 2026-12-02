# bitflyer-cli
[![Gem Version](https://badge.fury.io/rb/bitflyer-cli.svg)](https://badge.fury.io/rb/bitflyer-cli)
[![test](https://github.com/bitflyer-tools/bitflyer-cli/actions/workflows/test.yml/badge.svg)](https://github.com/bitflyer-tools/bitflyer-cli/actions/workflows/test.yml)
[![Code Climate](https://codeclimate.com/github/bitflyer-tools/bitflyer-cli/badges/gpa.svg)](https://codeclimate.com/github/bitflyer-tools/bitflyer-cli)
![Libraries.io dependency status for GitHub repo](https://img.shields.io/librariesio/github/bitflyer-tools/bitflyer-cli.svg)
![](http://ruby-gem-downloads-badge.herokuapp.com/bitflyer-cli?type=total)
![GitHub](https://img.shields.io/github/license/bitflyer-tools/bitflyer-cli.svg)

bitflyer-cli is a command-line tool for the BTC-CFD/JPY market on
[bitFlyer Crypto CFD](https://lightning.bitflyer.com/docs?lang=en#api-documentation).
This market uses `FX_BTC_JPY` as its API product code.

## Features

- Monitor the live execution price, net position, and estimated account balance.
- Get a Slack/Discord-compatible webhook notification on every price threshold
  crossing in either direction and every downward balance threshold crossing.
- Review active orders and recent fills, and request order cancellations.
- Place limit orders at the best price on the order book, schedule TWAP slices,
  and submit range-based stop and IFDOCO orders.
- Preview TWAP and IFDOCO orders before submitting them.
- Offset net exposure with a market order.

## Installation

Requires Ruby 3.3 or later.

Install the published gem from RubyGems.org:

```sh
gem install bitflyer-cli
```

To use commands documented here that are still awaiting a gem release, check out
this repository and run these commands from its root:

```sh
gem build bitflyer-cli.gemspec --output bitflyer-cli-local.gem
gem install ./bitflyer-cli-local.gem
bitflyer help
```

## Quick start

Set the `BITFLYER_API_KEY` and `BITFLYER_API_SECRET` environment variables
using a bitFlyer API key with permission to read positions and collateral.

```sh
export BITFLYER_API_KEY=your-bitflyer-api-key
export BITFLYER_API_SECRET=your-bitflyer-api-secret
```

Run the account summary to view your position and balance alongside the live
`FX_BTC_JPY` execution price. This command only reads market and account data.

```sh
bitflyer summary
```

![Example terminal output from bitflyer summary showing the execution price, net position, spread, and estimated balance](docs/images/summary-demo.png)

The example uses sample data. Press `Ctrl+C` to exit the live display.

Add `--notify-webhook-file PATH` with `--alert-price PRICE` and/or
`--alert-balance BALANCE` to post a Slack/Discord-compatible webhook
notification each time the live price rises to or above its threshold or
falls back below it. The estimated balance triggers a notification each time it
drops from at or above its threshold to below it.

Create a private file for the webhook URL.

```sh
(umask 077; touch "$HOME/.bitflyer-webhook")
chmod 600 "$HOME/.bitflyer-webhook"
```

Open the file in an editor and save the webhook URL on a single line. Then run:

```sh
bitflyer summary --notify-webhook-file "$HOME/.bitflyer-webhook" --alert-price 10000000 --alert-balance 50000
```

See [Getting started](docs/getting-started.md) for a walkthrough of the
summary display and open orders.

## Usage

See the [command reference](docs/reference.md) for options and environment variables.

```
Commands:
  bitflyer cancel_all                                          # request cancellation of all child orders for FX_BTC_JPY
  bitflyer cancel_order TYPE ID [--confirm-parent]             # request cancellation of one child order or parent strategy
  bitflyer counter_trade                                       # offset nonzero net exposure with a market order
  bitflyer executions                                          # show recent account executions for FX_BTC_JPY
  bitflyer help [COMMAND]                                      # Describe available commands or one specific command
  bitflyer ifdoco_by_range --amount=0.01 --type=buy --range=10000 --percentage=60  # create IFDOCO order by range based on current price
  bitflyer open_orders                                         # show active child orders and parent strategies
  bitflyer order_by_best -a=amount -t=buy/sell                 # create limit order by best price in the board
  bitflyer order_by_twap -a=amount -i=second -n=N -t=buy/sell  # order by using TWAP algorithm
  bitflyer stop_by_range --range=5000                          # create stop order by range based on current position
  bitflyer summary                                             # show current balance information
```

### Preview an order plan

```sh
bitflyer ifdoco_by_range --amount=0.01 --type=buy --range=10000 --percentage=60 --dry-run
bitflyer order_by_twap --amount=0.01 --type=buy --number-of-times=3 --interval=10 --dry-run
```

Both commands validate the inputs and print a local plan without trading
credentials or order submission. IFDOCO reads the current public ticker and
shows the reference price and all three legs, including the rounded exit prices.
A later invocation fetches a fresh ticker and may calculate different prices.
TWAP shows the side, size per slice, slice count, total BTC, interval, and planned
time between the first and last slices. It runs without network access or waits.

### Set a stop by range

`stop_by_range` checks active parent orders before submitting. If it finds a
standalone stop for the same market, side, trigger price, and size, it prints
the existing stop and its parent order ID. Otherwise, if any active standalone
stop already covers the same market and closing side, the CLI reports the
conflicting parent order IDs and exits with status 1 without submitting a stop.

Runs on the same machine and OS account coordinate when they use the same API
key, market, and closing side. The CLI tracks accepted stops in a local submission
record. It stores records under
`$XDG_STATE_HOME/bitflyer-cli/stops` (default `~/.local/state/bitflyer-cli/stops`).
If a previously accepted stop is still awaiting confirmation, the retry shows its
acceptance ID and recorded trigger price and size, when available.
If a connection error, HTTP 5xx response, or conflicting acceptance and error
fields leave acceptance unverified, the CLI exits with status 1 and prints the
submission record's path. While acceptance remains unverified, a retry exits
with status 1 and suppresses resubmission.
Check the order in bitFlyer before retrying. Once you confirm the outcome, remove
the unverified record at the path shown by the CLI. The CLI uses up to 64
persistent `slot-*.lock` files in this directory. Keep those files in place.
When upgrading from a version that uses one lock file per stop, finish all
running `stop_by_range` commands before using the new version. You can then
remove the older lock files whose names are a SHA-256 digest followed by `.lock`.

The CLI retains a completed stop's record even when it accepts a stop with
different parameters, so a stale position snapshot cannot trigger a duplicate
order with the same parameters. Archived completions live in the `stops/completed`
subdirectory. The next counter-trade check moves archives from the older layout
into this subdirectory. Finish running older CLI versions before upgrading and
use the upgraded CLI for subsequent retries.
If a new position needs a stop with those same
parameters, verify the new position and the old
stop's completion in bitFlyer, then remove the completed record at the path
shown by the CLI while no `stop_by_range` commands are running. A completed
record with a different trigger price or size allows a new stop after the
active-order and position checks pass. Older records without stop parameters
require manual reconciliation if the stop completed. Confirm the old order and
the current position in bitFlyer before removing the record at the reported path
while no `stop_by_range` commands are running.

When reconciling a recorded acceptance ID, the CLI makes up to 10 requests
across terminal parent-order states. If a communication error interrupts the
lookup or the limit prevents confirmation, the CLI exits with status 1,
reports the record path, and keeps the record to prevent resubmission.

For a canceled, expired, or rejected stop, the CLI requires a confirmed zero
executed size before replacing it with the same parameters. If the stop filled
in part or its executed size is unknown, the CLI keeps the record and reports
its path. Confirm the fill and the updated position in bitFlyer before retrying.

`stop_by_range` also joins the `counter_trade` lock for the same product and
state directory, so the two commands cannot check active orders and submit at
the same time. If a `counter_trade` record for the product is still pending,
`stop_by_range` exits with status 1 without submitting a stop, since the
position it fetched may not yet reflect the offset.

### Offset a position

Before sending an offset, `counter_trade` checks active parent orders for the
market. An active standalone stop, stop-limit, or trailing stop on the offset
side blocks the trade, as does a configured exit of an active OCO or IFDOCO
strategy that matches the offset market and side. The check covers conditional
exits awaiting activation. An unverifiable lookup blocks the trade. The
command prints the parent order ID when available so you can resolve the
order before retrying.

After checking for stops, the command reads net exposure again and aborts if it
has changed.

An unverified local stop submission also blocks the offset and the CLI prints
the record path. Stop records do not store the account or side separately from
their hashed filename, so any unverified record in the shared stop state
directory blocks the offset. Check the stop outcome and current position in
bitFlyer before removing the unverified record and retrying.

Both `stop_by_range` and `counter_trade` request up to 10 pages of active parent
orders. If the scan needs another page to determine whether a stop exists, the
command reports a lookup error and exits with status 1 without submitting an order.

`bitflyer counter_trade` coordinates runs for each product on the same machine
when they share an OS account and state directory. The command saves a record
under `$XDG_STATE_HOME/bitflyer-cli/counter-trades` (default
`~/.local/state/bitflyer-cli/counter-trades`) before sending the market order.
A later run uses the original API key to check the previous order and waits for
the position to reflect its fills before sizing another offset. While a record
is pending, runs using other API keys are blocked for that product as well.

If the CLI cannot confirm acceptance, the final order state, or the resulting
exposure, it exits with status 1 and shows the record path. Retry to check the
order and position again. bitFlyer omits a canceled, expired, or rejected order
from the order history lookup when it never received a fill, so a retry whose
previous offset never filled gets an empty result instead of a terminal order.
The CLI treats that empty result the same as an unverifiable lookup: it keeps
the record and reports the acceptance ID and record path rather than guessing
the outcome. If automatic reconciliation cannot complete, check in bitFlyer
that the order was never accepted or is no longer live and that the current
position reflects all fills. Once confirmed, remove the JSON record at the
displayed path while no `counter_trade` commands are running. Keep the `.lock`
file in place.

### List and cancel open orders

Run `bitflyer open_orders` to see active orders for `FX_BTC_JPY`. The child order list
shows the remaining size after any partial fills. The parent strategy list shows
the strategy type, such as STOP or IFDOCO, and the order date. The CLI fetches
all pages of active parent strategies and reports a lookup error if it cannot
verify a page. The child order list uses the exchange's default result limit.

Run `bitflyer cancel_all` to request cancellation of all child orders for
`FX_BTC_JPY`. To cancel a parent strategy, use
`bitflyer cancel_order parent ID --confirm-parent`.

Copy the order ID from the relevant section and specify its type explicitly.

```sh
bitflyer cancel_order child JOR20150707-084555-022523
bitflyer cancel_order parent JCO20150925-055555-022222 --confirm-parent
```

Canceling a parent strategy also cancels its associated orders. The required
`--confirm-parent` flag works in scripts without an interactive prompt.
The CLI reports when bitFlyer accepts or rejects the request. Network errors
and HTTP 408 or 5xx responses leave acceptance unverified. Rejected and unverified
requests exit unsuccessfully. Run `bitflyer open_orders` again to check the
order's status.

### Review account executions

Run `bitflyer executions` with an API key that has permission to list executions.
The terminal table shows up to 100 recent fills for `FX_BTC_JPY`, with one row
per fill. Each row includes the execution time, side, price, size, commission,
child order ID, and acceptance ID.

Copy the Order ID from the Child orders section of `bitflyer open_orders`, or
copy the `child_order_acceptance_id` printed for an accepted TWAP slice. Pass
one of the IDs to limit the page to fills for that order, even after it leaves
the active order list.

```sh
bitflyer executions
bitflyer executions --child-order-id JOR20150707-084555-022523
bitflyer executions --child-order-acceptance-id JRF20150707-050237-639234
```

Add `--all` to page backward through the entire execution history instead of
just the latest 100 fills, and `--export PATH` to write the result as CSV
(with a header row, in the same column order as the table) instead of
printing a table. The export creates an owner-only file and replaces any
existing destination after the CSV is complete. Combine both to export the full
history, for example for bookkeeping or Japan's annual report of realized
gains on margin FX trading:

```sh
bitflyer executions --all --export executions.csv
```

An empty result prints `No executions found.` in table mode. With `--export`,
it creates or replaces the CSV with only the header row. A failed lookup,
including exceeding the pagination request limit, prints an error to stderr,
exits unsuccessfully, and leaves the export destination untouched.
If the CSV cannot be written to the requested destination, the CLI prints the
path and the filesystem error to stderr and exits unsuccessfully.

## Troubleshooting

Both `stop_by_range` and `counter_trade` require an account-owned submission
directory with group and other write permissions disabled. Use a state path
without symbolic links or `..` components and with ancestors protected from
modification by other OS users.

For help with credentials, missing prices, and order status, see
[Troubleshooting](docs/troubleshooting.md).

### TWAP submission results

`--interval` must be finite and between 0 and 2,147,483,647 seconds, inclusive.
The command rejects invalid intervals before sending any slices.

`bitflyer order_by_twap` reports the number of slices accepted, rejected,
unverified, and unattempted. If a transport error, gateway error, or malformed
response leaves a slice's acceptance unverified, the command stops the schedule
without retrying that slice and exits with status 1.
Ctrl+C also stops the schedule and reports the partial totals before exiting
unsuccessfully. A slice interrupted during submission is unverified. A slice
still waiting to be submitted is unattempted.

## Contributing

Bug reports and pull requests are welcome on GitHub at https://github.com/unhappychoice/bitflyer-cli. This project is intended to be a safe, welcoming space for collaboration, and contributors are expected to adhere to the [Contributor Covenant](http://contributor-covenant.org) code of conduct.


## License

The gem is available as open source under the terms of the [MIT License](http://opensource.org/licenses/MIT).


## Author

[@unhappychoice](https://unhappychoice.com)
