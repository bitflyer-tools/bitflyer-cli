# Getting started

Use bitflyer-cli to check your bitFlyer Crypto CFD account and active orders
for the BTC-CFD/JPY market (`FX_BTC_JPY`). The commands in this walkthrough
only read market and account data.

## Install the CLI

With Ruby 3.3 or later, install the gem and check that the executable is
available in your shell.

```sh
gem install bitflyer-cli
bitflyer help
```

## Set up API access

Use a bitFlyer API key with permission to read positions and collateral for
the account summary. To follow the open orders step, also grant permission
to list child and parent orders.

Export the credentials in the shell where you will run the CLI. Replace the
placeholders with your API key and secret.

```sh
export BITFLYER_API_KEY=your-bitflyer-api-key
export BITFLYER_API_SECRET=your-bitflyer-api-secret
```

## Read the live account summary

```sh
bitflyer summary
```

- **Current** shows the latest execution price received from the market feed.
- **Position** shows the average entry price and signed net position size.
- **Spread** shows the live price minus the average entry price, or zero when
  the position is flat.
- **Balance** shows collateral plus the estimated position profit or loss,
  with the profit or loss in parentheses.

The display can show `Current: Stale` while it waits for its first price.
Press `Ctrl+C` to return to the shell.

Add `--notify-webhook-file PATH` with `--alert-price PRICE` and/or
`--alert-balance BALANCE` to receive Slack- or Discord-compatible webhook
notifications. The first reading for each alert establishes its starting side.

- The live price triggers a notification each time it rises from below its
  threshold to the threshold or higher, or falls back below it.
- The estimated balance triggers a notification each time it drops from at or
  above its threshold to below it. Recovering to the threshold or higher lets
  the next drop trigger another notification.

Create a private file for the webhook URL.

```sh
(umask 077; touch "$HOME/.bitflyer-webhook")
chmod 600 "$HOME/.bitflyer-webhook"
```

Open the file in an editor and save the webhook URL on a single line. Then run:

```sh
bitflyer summary --notify-webhook-file "$HOME/.bitflyer-webhook" --alert-balance 50000
```

## Check active orders

```sh
bitflyer open_orders
```

Look under **Child orders** for individual active orders and their remaining
size. Look under **Parent strategies** for active strategies such as STOP or
IFDOCO. Each section shows `None.` when it has no results.

See [Troubleshooting](troubleshooting.md) if a credential is missing, the
price stays stale, or an expected order is missing from the list.
