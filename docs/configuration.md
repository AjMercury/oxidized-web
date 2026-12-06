# Basic configuration
The RESTful API and web interface are enabled by installing the `oxidized-web`
gem and configuring the `extensions.oxidized-web:` section in the configuration
file:
```yaml
extensions:
  oxidized-web:
    load: true
    # enter your configuration here
```

You can set the following parameter:
- `load`: `true`/`false`: Enables or disables the `oxidized-web` extension
  (default: `false`)
- `listen`: Specifies the interface to bind to (default: `127.0.0.1`). Valid
  options:
  - `127.0.0.1`: Allows IPv4 connections from localhost only
  - `'[::1]'`: Allows IPv6 connections from localhost only
  - `<IPv4-Address>` or `'[<IPv6-Address>]'`: Binds to a specific interface
  - `0.0.0.0`: Binds to any IPv4 interface
  - `'[::]'`:  Binds to any IPv4 and IPv6 interface
- `port`: Specifies the TCP port to listen to (default: `8888`)
- `url_prefix`: Defines a URL prefix (default: no prefix)
- `vhosts`: A list of virtual hosts to listen to. If not specified, it will
  respond to any virtual host.

## Examples

```yaml
# Listen on http://[::1]:8888/
extensions:
  oxidized-web:
    load: true
    listen: '[::1]'
    port: 8888
```

```yaml
# Listen on http://127.0.0.1:8888/
extensions:
  oxidized-web:
    load: true
    listen: 127.0.0.1
    port: 8888
```

```yaml
# Listen on http://[2001:db8:0:face:b001:0:dead:beaf]:8888/oxidized/
extensions:
  oxidized-web:
    load: true
    listen: '[2001:db8:0:face:b001:0:dead:beaf]'
    port: 8888
    url_prefix: oxidized
```

```yaml
# Listen on http://10.0.0.1:8000/oxidized/
extensions:
  oxidized-web:
    load: true
    listen: 10.0.0.1
    port: 8000
    url_prefix: oxidized
```

```yaml
# Listen on any interface to http://oxidized.rocks:8888 and
# http://oxidized:8888
extensions:
  oxidized-web:
    load: true
    listen: '[::]'
    url_prefix: oxidized
    vhosts:
     - oxidized.rocks
     - oxidized
```

# Hide node vars
Some node vars (enable, password) can contain sensible data. You can list the
vars to be hidden under `hide_node_vars`:
```yaml
extensions:
  oxidized-web:
    load: true
    hide_node_vars:
     - enable
     - password
```

## MikroTik change audit

To collect RouterOS change events using the same connection as the configuration
backup, add the following line to `$OXIDIZED_HOME/model/routeros.rb` (default
`~/.config/oxidized/model/routeros.rb`, under the service account). Create the
`model` directory if needed. If you already have a local override that extends
the bundled RouterOS model, add the line after that model is loaded.

```ruby
require 'oxidized/web/routeros_audit_model'
```

Start Oxidized with the updated Web gem and the local model in place. Keep the
device model set to `routeros` and use SSH exec (the model's default, with
`ssh_no_exec` off). The account must
be able to read `/log` as well as export the configuration. Validate on one
router by making a change with a different RouterOS account, running a backup,
and opening the device's **Configuration history → RouterOS change log**.

On each poll, the extension saves the available change events in
`web-routeros-audit.sqlite3` in the Oxidized configuration directory. The page
shows the action, the user or automation named by RouterOS, the router's reported
time and when Oxidized read it. Raw command arguments can contain secrets and
are omitted from the audit database. Core input debug logs can still contain
the original output. Keep debug logging off on production devices unless needed
for troubleshooting.

The first poll includes events still in the router's `memory` buffer. If the
router stores change events in a different RAM buffer, set `routeros_audit_buffer`
under Oxidized `vars` to that memory action's name. Reading one buffer avoids
counting copies written to multiple actions. Subsequent polls record additional
events even if no Git revision is created. The Git author describes who saved
the snapshot. The audit does not tie individual diff lines to an account. If
the buffer rolls over, is cleared, or the router reboots between polls, events
can be lost before collection. Use continuous remote logging when you need to
cover those gaps.

This local model also normalizes the standalone GPS default
`/system gps` → `set set-system-time=no` before comparing backups. Other GPS
settings remain in the configuration. Existing Git revisions are retained.
If the last saved configuration contains the default, the next poll can save
one revision that removes it.

## Administrator operations

Inventory writes, source reload, and manual backup use HTTP Basic
authentication. Configure both environment variables in the Oxidized systemd
service before enabling these operations:

```ini
Environment=OXIDIZED_WEB_ADMIN_USERNAME=oxidized-admin
EnvironmentFile=/etc/oxidized/web-admin.env
```

Store `OXIDIZED_WEB_ADMIN_PASSWORD` in a root-owned environment file with mode
`0600`; systemd reads it before starting the `oxidized` service account. Do not
put passwords in the Oxidized YAML file or in command-line arguments. Without both values, protected
operations return `503 Service Unavailable`.

Use HTTPS at the reverse proxy and preserve the browser's `Host` header. The
Web application checks the authenticated user and requires an `Origin` or
`Referer` matching that host for every state-changing request. It does not
accept proxy identity headers. Configure `vhosts` with the public hostname to
restrict accepted hosts.

Optional read-only management access can use `OXIDIZED_WEB_VIEWER_USERNAME`
and `OXIDIZED_WEB_VIEWER_PASSWORD`. The viewer can inspect/export the inventory
but cannot edit, delete, reload, or queue backups. Administrator credentials
remain required for all writes; the read-only account does not replace them.

The protected reload and manual-backup actions use `POST`; the former `GET`
forms of `/reload` and `/node/next/...` no longer perform state changes. The
existing `PUT /node/next/...` JSON API remains available to authenticated
administrators and now requires the same-origin check.

Device management currently supports only a plaintext CSV source with mapped
`name`, `model`, and `ip` fields. It refuses SQL, HTTP, NetBox, GPG-encrypted
CSV, unsupported delimiter/mapping layouts, and Core versions without the
history-preserving reload option. `description`, `enable`, `ssh_port`, and
`telnet_port` are shown only when mapped; ports use Core's `ssh_port` and
`telnet_port` node variables. Blank credential fields on edit keep the
existing stored values.
