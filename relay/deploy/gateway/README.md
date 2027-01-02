# The push service

`agent-sign-gateway` sends banners for relays that have no Apple push key. Only the publisher of the app runs
it. A relay with its own `apns` block does not need it. The protocol is in
[docs/design.md](../../../docs/design.md), "The push service".

## Security

**What a relay with a ticket can do.** It can send banners with the fixed text to that phone until the ticket
ends. That is at most 91 days. This version has no revoke, so removing a relay in the app does not end its
ticket here. The limits still count, but they also help such a relay: with two tickets for one phone, for example an old and
a new one, it can use up the limit of that phone. The service then keeps a few pushes for each other relay with a good push in the last
24 hours, for at most 8 relays of a phone. The rest get none, for up to a day. A restart of the service forgets which
relays had a good push. The requests still wait in the app. "Run it" says how to stop all pushes at once.

**What the service sees.** It sees the push address of a phone, the address of the relay, and the time. It can
link the relays of one phone. It cannot read a request, approve it, or sign.

**What a thief of the server can do.** A thief gets the APNs key and can show banners with any text. A
banner is only a hint. Only the card in the app counts.

**What it keeps.** It writes no file. In memory it has nonces for 5 minutes, or longer after its clock was wrong, and counters under a keyed hash
for about 24 hours. The hash key is new at each start.

**What it logs.** It logs starts, stops, alarms, and totals for each day. It never logs a token, a ticket, a
blob, an address, or a line for one push. The company that runs the proxy in front, such as Fly.io or Cloudflare, can
see addresses and times. The proxy of Fly.io can also write its own errors to the log of the app.

**Known limits**

- Anybody can make a ticket for a push address that they know. The limits are the only brake.
- A restart forgets all counters and nonces. A copied call can then pass once more, for at most 4 minutes.
- The counters start with the first use. So a caller can use two limits in a short time, around a new start.
- After 2000 dead push addresses in an hour, a caller that sent one of them waits. Any other caller passes,
  because after a restart every relay is new.
- After 5000 in an hour, each caller with no good push in the last 24 hours waits too. A stranger with many
  addresses can cause this on purpose.
- A caller with about 50 live push addresses can use up the default daily cap in a few hours. The alarm says
  `the daily cap is reached`. Raise `GATEWAY_DAILY_CAP`, and deploy again. The restart also clears the counters.
- People behind one shared address share its limits. An IPv6 /64 has the limits of one address, and a /48 has
  10 times as much.
- With 200 open calls, the next one gets `off`. Many addresses together can cause this on purpose.
- The service counts at most 100000 IPv4 addresses and IPv6 /48s at one time. When the table is full, each address
  that is not in it waits. Somebody with a very large network can cause this on purpose.
- A wrong topic makes Apple refuse every push address. The relays then get `apple` and keep their tickets. An
  alarm names `GATEWAY_APNS_TOPIC`. One caller with an address of another app also causes this alarm.
- A wrong `GATEWAY_HOST` or a wrong ticket key gives `unknown_key`. The relays then drop their tickets, and each
  phone must make a new one.

## Settings

| Variable | Value |
|----------|-------|
| `GATEWAY_HOST` | The host name in the app and in each relay. A ticket works only for this name |
| `GATEWAY_LISTEN` | IP address and port. Default: `127.0.0.1:8080`. An IPv4 address takes only IPv4 |
| `GATEWAY_CLIENT_HEADER` | The header with the address of the client. Default: none, and the socket address counts |
| `GATEWAY_DAILY_CAP` | The most pushes in a day, for all. Default: 20000. At most 100000 |
| `GATEWAY_OFF` | `1` answers each push with `off` |
| `GATEWAY_APNS_KEY_ID`, `GATEWAY_APNS_TEAM_ID` | The ID of the APNs key, and the team |
| `GATEWAY_APNS_TOPIC` | The bundle ID of the app |
| `GATEWAY_APNS_KEY` | **Secret.** The text of the `.p8` file |
| `GATEWAY_TICKET_KEYS` | **Secret.** The file from `keygen` |

Each secret can also be a file: set `GATEWAY_APNS_KEY_FILE` or `GATEWAY_TICKET_KEYS_FILE` in its place.

Set `GATEWAY_CLIENT_HEADER` only behind a proxy that always replaces this header. If not, a caller can name any
address. With the setting, a call that has no such header, or two of them, gets `bad_request`.

## Set up on Fly.io

1. Make an APNs key at Apple that is **Topic Specific** for the app, for production only. `check` cannot see
   this. A key for the whole team can push to every app of the team.
2. Change `app`, `primary_region`, and `GATEWAY_HOST` in `fly.toml`.
3. Make the ticket key outside the repo, and keep a copy in a safe place. The command prints the public key for
   the app. Without the private key, each ticket is lost.

   ```sh
   cd relay
   go run ./cmd/agent-sign-gateway keygen ~/agent-sign-ticket-keys
   ```

4. Make the app on a private network of its own. Then no other app of the organization can reach it there.

   ```sh
   fly apps create <app> --network <app>
   ```

5. Set the secrets through standard input, so that the shell history does not hold them.

   ```sh
   {
     printf 'GATEWAY_APNS_KEY_ID=<key ID>\nGATEWAY_APNS_TEAM_ID=<team ID>\nGATEWAY_APNS_TOPIC=<bundle ID>\n'
     printf 'GATEWAY_APNS_KEY="""%s"""\n' "$(cat <file>.p8)"
     printf 'GATEWAY_TICKET_KEYS="""%s"""\n' "$(cat ~/agent-sign-ticket-keys)"
   } | fly secrets import --stage --app <app>
   ```

6. Deploy exactly one machine. Without `--ha=false`, Fly.io makes a spare one, and each then has its own limits.

   ```sh
   fly deploy . --config deploy/gateway/fly.toml --dockerfile deploy/gateway/Dockerfile \
     --ignorefile deploy/gateway/Dockerfile.dockerignore --ha=false
   fly scale show --app <app>
   ```

   The count must be 1. If it is not, run `fly scale count 1 --app <app>`.

7. Point the host name at the app, and add its certificate with `fly certs add <host> --app <app>`.
8. Open `https://<host>/healthz`. It answers `ok`.
9. Do the two tests in the next section before anyone else uses the service.

To test the settings on your own computer, set the same variables and run `agent-sign-gateway check`. It sends
nothing. Compare each public key with the key in the app.

## Set up on your own server, behind a Cloudflare Tunnel

The service needs one small Linux server with Docker. No port of it is open to the internet. The service and `cloudflared`
share a Docker network of their own, because a caller that goes around the tunnel can name any address.

1. Make the APNs key and the ticket key: steps 1 and 3 of "Set up on Fly.io".
2. Build the image in the folder `relay/`: `docker build -f deploy/gateway/Dockerfile -t agent-sign-gateway .`
3. Put the settings in `/etc/agent-sign-push/env`, one `NAME=value` in each line. Set `GATEWAY_LISTEN` to `0.0.0.0:8080`,
   `GATEWAY_CLIENT_HEADER` to `CF-Connecting-IP`, `GATEWAY_APNS_KEY_FILE` to `/keys/apns.p8`, and
   `GATEWAY_TICKET_KEYS_FILE` to `/keys/tickets`. Put these two files in `/etc/agent-sign-push/keys`. The service runs as
   the user 65532, so the files must belong to it. Then run exactly one container of the service, in the new network. Do not
   publish a port with `-p`:

   ```sh
   sudo chown -R 65532:65532 /etc/agent-sign-push/keys
   sudo chmod -R u=rX,go= /etc/agent-sign-push/keys
   sudo docker network create agent-sign-push
   sudo docker run -d --name agent-sign-push --network agent-sign-push --restart unless-stopped \
     --env-file /etc/agent-sign-push/env -v /etc/agent-sign-push/keys:/keys:ro agent-sign-gateway
   ```

4. Make a tunnel only for this service, to `http://agent-sign-push:8080`. Let it pass only `/v1/push` and `/healthz`. Run
   `cloudflared` in the same network, with the token of the tunnel in a file that the user 65532 can read:

   ```sh
   sudo docker run -d --name agent-sign-push-tunnel --network agent-sign-push --restart unless-stopped \
     -v /etc/agent-sign-push/tunnel-token:/token:ro cloudflare/cloudflared:latest \
     tunnel --no-autoupdate run --token-file /token
   ```

5. At Cloudflare, turn off Browser Integrity Check and the cache for this host name. Bot Fight Mode must be off for the whole
   domain. The callers are programs, and a challenge stops them. Keep "Remove visitor IP headers" off. Keep
   [Pseudo IPv4](https://developers.cloudflare.com/network/pseudo-ipv4/) off too. With "Overwrite Headers", it puts a made-up
   IPv4 address in `CF-Connecting-IP` for each IPv6 caller, and the limits for an IPv6 network no longer work.
6. Keep `cloudflared` at the log level `info`. The level `debug` writes the headers of each call.
7. Check that no other container reaches the service:

   ```sh
   sudo docker port agent-sign-push
   sudo docker network inspect -f '{{range .Containers}}{{.Name}} {{end}}' agent-sign-push
   ip=$(sudo docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' agent-sign-push)
   sudo docker run --rm --network agent-sign-push busybox wget -T 5 -qO- "http://$ip:8080/healthz"
   sudo docker run --rm busybox wget -T 5 -qO- "http://$ip:8080/healthz"
   ```

   The first command must print nothing, and the second one only the two names. The call from inside must print
   `ok`. The last call, from outside, must end with `download timed out`.
8. Do the two tests in the next section.

**Nothing else may reach the port.** A caller that goes around the tunnel can name any address in the header. A program on the
server itself still reaches the container, so give no other person an account there. Keep the secrets out of backups that are
not encrypted.

The commands with `fly` in the next sections are for Fly.io. Here, `docker stop` stops all pushes. A container with the restart rule
`unless-stopped` stays stopped after a reboot. Read the alarms with `docker logs`.

## Test it after the first deployment

Do both tests again after a change of the proxy, the topic, or the APNs key.

**1. One real push.** It shows that the APNs key, the topic, and the ticket key are right.

1. Take a phone with the app from TestFlight or the App Store. A build from Xcode does not work here.
2. Set `push_gateway` on your own relay to `https://<host>`, and restart the relay.
3. Open the app and turn on banners for this relay. Then close the app.
4. Make one request on the relay. The phone must show a banner in a few seconds.
5. Run `sudo agent-sign health` on the relay. It must print `ok`.
6. Run `fly logs --app <app>`. There must be no line with `alarm:`.

**2. A forged `Fly-Client-IP` header.** It shows that the proxy replaces the header of the caller. Each call
below names another address, and each one is a failure:

```sh
for i in $(seq 1 61); do
  curl -4 -s -o /dev/null -w '%{http_code}\n' -H "Fly-Client-IP: 203.0.113.$i" -d '{}' https://<host>/v1/push
done | sort | uniq -c
```

The result must be 60 times `400` and one time `429`: all calls count for your real address. With 61 times
`400`, the service believes the caller, or it gets two headers. Then set `GATEWAY_OFF` to `"1"`, deploy, and
find the cause.

Behind Cloudflare, this test is different, because Cloudflare refuses a call that has its own `CF-Connecting-IP`:

1. Send the 61 calls without the `-H` option. The result must be 60 times `400` and one time `429`.
2. Send one call with `-H "CF-Connecting-IP: 203.0.113.1"`. The result must be `403`, from Cloudflare.
3. Send one call from another network, such as a phone. The result must be `400`. With `429`, all callers share one limit.

Your address now waits for up to an hour. `fly apps restart <app>` ends the wait.

## Run it

- **Alarms** are log lines that start with `alarm:`. Each kind comes at most once an hour. Read them with
  `fly logs --app <app>`.
- **The clock:** when the clock of the service is more than 2 minutes off, no push passes, and `/healthz` still answers
  `ok`. The alarm `many callers have another time` comes when 3 addresses have another time within an hour, with no good
  push between. With fewer relays there is no alarm: look at `clock=` in the daily totals.
- **Stop all pushes now:** stop each machine. This needs no build.

  ```sh
  fly machine list --app <app>
  fly machine stop <machine ID> --app <app>
  fly secrets set GATEWAY_OFF=1 --stage --app <app>
  ```

  The proxy starts no stopped machine, because `auto_start_machines` is `false`. `fly scale count 0 --app <app>` removes
  all machines in one step. The secret wins over the same name in `[env]`, so the next deploy stays
  off. Do not start a machine by hand before that: only a deploy is sure to read the secret.
- **Send pushes again:** run `fly secrets unset GATEWAY_OFF --stage --app <app>`, make sure that `fly.toml` has `"0"`, and
  deploy with the command of step 6. A deploy does not start a stopped machine, and the count includes it. If the
  machine is stopped, run `fly machine start <machine ID> --app <app>`. Then check that `https://<host>/healthz` answers `ok`.
- **Stop pushes with a clear answer to the relays:** set `GATEWAY_OFF` to `"1"` in `fly.toml`, and deploy again. The machine must
  run, so start a stopped one.
- **Open calls:** the service refuses a call above 200 open ones at once. Keep `hard_limit` in `fly.toml` well above
  that. If not, the proxy holds calls back, and the service cannot refuse them.
- **Never use a key ID again.** Not for another key, and not after you remove the old line. `keygen` takes the
  highest ID in the file plus 1. So keep the line with the highest ID, and never start a new file.
- **Lost key file:** make a new file with `keygen`. Then change the ID in its line to a number that you never used.
- **New ticket key:** run `keygen` on the same file. It adds a key with the next ID. Set the secret, deploy, and
  then put the new public key into the app. Remove the old line 91 days after the last app with the old key
  made a ticket. An earlier removal gives those relays `unknown_key`, and their phones make new tickets.
- **New APNs key:** set the key and its ID together. Then revoke the old key at Apple.
