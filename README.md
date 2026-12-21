<!-- Copyright 2026 Finite Labs, LLC. Licensed under the GNU AGPL-3.0. -->

<img alt="Kohler Generators" src="./images/header.png" width="500"/>

______________________________________________________________________

# <span style="color:#336EE5">Overview</span>

> DISCLAIMER: This software is neither affiliated with nor endorsed by either
> Control4 or KOHLER.

Bring KOHLER home standby generators into Control4. This account driver signs in
to the homeowner's KOHLER account, finds every generator on it, and adds a
companion **Kohler Generator** driver for each one, so each generator appears in
its room in the Control4 app.

# <span style="color:#336EE5">Index</span>

<div style="font-size: small">

- [System Requirements](#system-requirements)
- [Included Drivers](#included-drivers)
  - [Kohler Generators](#kohler-generators)
  - [Kohler Generator](#kohler-generator)
    - [Generator Page](#generator-page)
- [Compatibility](#compatibility)
- [Installer Setup](#installer-setup)
  - [Driver Installation](#driver-installation)
  - [Driver Setup](#driver-setup)
    - [Driver Properties](#driver-properties)
      - [Cloud Settings](#cloud-settings)
      - [Account Settings](#account-settings)
      - [Driver Settings](#driver-settings)
      - [Generator Settings](#generator-settings)
    - [Driver Actions](#driver-actions)
  - [Connections](#connections)
  - [Programming Reference](#programming-reference)
- [Support](#support)
- [Changelog](#changelog)

</div>

# <span style="color:#336EE5">System Requirements</span>

- Control4 OS 3.3.0 or later
- A KOHLER account with at least one generator set up in the KOHLER Energy
  Management app
- Internet access from the Control4 controller

# <span style="color:#336EE5">Included Drivers</span>

## Kohler Generators

The account driver, and the driver to add first. Enter the KOHLER account's
email and password; it signs in, finds every generator on the account, and
creates a connection for each one. The **Kohler Generator** drivers bind to
those connections, so the account driver is the only place the account is signed
in and the only driver that reaches the KOHLER cloud.

**Key features:**

- Sign-in with the KOHLER account's email and password
- Automatic discovery of every generator on the account
- One companion generator driver per generator, added, bound and named on its
  own after sign-in
- Account Connected and Account Disconnected events for programming
- Generators read on a configurable poll interval

## Kohler Generator

The companion driver. One is added per generator, bound to its connection on the
account driver. It shows the generator in its room and reports whether the
generator is reaching the KOHLER cloud.

**Key features:**

- The generator's status, power source and readings, with its model, serial
  number, firmware, fuel and dealer
- Events, conditionals and contact outputs for outage programming
- Commands to start and stop an exercise, change the exercise schedule and
  switch load-shed loads
- A generator page in the Control4 app

### Generator Page

Selecting a generator in the Control4 app, on a touchscreen or a phone, opens
its page.

<img alt="The generator page" src="./images/ui-page.png" width="640"/>

1. **Top card** - whether the house is on utility or generator power, the
   engine's state, the switch position and when the generator last reported.
1. **Exercise** - the schedule, the next and last exercise, and buttons to start
   or stop an exercise and change the schedule.
1. **Now** - the readings this generator's controller reports.
1. **Loads** - a switch for each load-shed load, shown only when Load Control is
   On and the generator has a load control module.
1. **Alerts** - active alerts, with the event log under History.
1. **Service** - maintenance dates, the dealer and the generator's details.

The Kohler Generator driver's documentation covers the page in full.

# <span style="color:#336EE5">Compatibility</span>

Any KOHLER home standby generator set up in the KOHLER Energy Management app
works. The driver reads the generator through KOHLER's cloud, so a reading can
be a few minutes old, and a reading the generator's controller does not report
has no value.

# <span style="color:#336EE5">Installer Setup</span>

> ⚠️ Only a **_single_** Kohler Generators driver is required per KOHLER
> account. It adds one **Kohler Generator** driver per generator.

## Driver Installation

1. Download the latest `control4-kohler-generators.zip` from
   [Github](https://github.com/finitelabs/control4-kohler-generators/releases/latest).

1. Extract and
   [install](https://www.control4.com/help/c4/software/cpro/dealer-composer-help/content/composerpro_userguide/adding_drivers_manually.htm)
   `kohler_generators.c4z`. The **Kohler Generator** driver comes with it.

1. Use the "Search" tab to find the "Kohler Generators" driver and add it to
   your project.

1. Enter the KOHLER account's [`Email`](#email) and [`Password`](#password).

1. After a few moments the [`Login Status`](#login-status-read-only) shows
   `Logged In` and the [`Driver Status`](#driver-status-read-only) shows
   `Connected` with the number of generators found. If it does not, set the
   [`Log Mode`](#log-mode--off--print--log--print-and-log-) property to `Print`,
   run [Reconnect](#reconnect), and check the Lua output window for details.

1. The driver then adds a "Kohler Generator" driver for each generator on the
   account in its own room, binds it, and names it after the generator. A
   generator added to the account later gets its driver the same way.

You can also install `kohler_generator.c4z` and add the "Kohler Generator"
drivers yourself and bind each one to a generator connection on the "Kohler
Generators" driver in the "Connections" tab; Add Generators then uses any
unbound ones in this driver's room before adding new drivers.

Each companion driver includes its own documentation accessible from within
Composer Pro. Refer to the **Kohler Generator** driver documentation for its
property and programming reference.

## Driver Setup

### Driver Properties

#### Cloud Settings

##### Automatic Updates \[ Off | **_On_** \]

Enables or disables automatic driver updates from GitHub releases.

##### Update Channel \[ **_Production_** | Prerelease \]

Sets the update channel considered during automatic updates from GitHub
releases.

#### Account Settings

##### Email

Sets the email address the homeowner signs in to the KOHLER Energy Management
app with.

##### Password

Sets the KOHLER account's password. It is hidden in Composer and never written
to the logs.

##### Login Status (read-only)

Displays the sign-in state: `Logged In`, `Logging in...`,
`Enter email and password`, `Invalid email or password`, `Sign-in refused`,
`KOHLER refused access` or `Login failed`. `Sign-in refused` means KOHLER would
not let the account sign in here, most often because the account asks for a
second sign-in step; the driver does not try again until the email or password
changes or you run Reconnect. `KOHLER refused access` means the account signed
in but KOHLER would not let it read the generators. After it, and after
`Login failed`, the driver tries again on its own, waiting longer each time.

#### Driver Settings

##### Driver Status (read-only)

Displays the current status of the driver (`Connected (2 generators)` once
signed in).

##### Driver Version (read-only)

Displays the current version of the driver.

##### Log Level \[ 0 - Fatal | 1 - Error | 2 - Warning | **_3 - Info_** | 4 - Debug | 5 - Trace | 6 - Ultra \]

Sets the logging level. Default is `3 - Info`.

##### Log Mode \[ **_Off_** | Print | Log | Print and Log \]

Sets the logging mode. Default is `Off`.

#### Generator Settings

##### Poll Interval \[ 30 seconds | **_60 seconds_** | 120 seconds | 300 seconds | 900 seconds \]

Sets how often the driver reads the account's generators. Default is
`60 seconds`. While a generator's engine runs or its utility power is out, the
driver reads it every 15 seconds instead. It reads each generator's alerts and
event log every 2 minutes, and sooner when its alerts or status change.

### Driver Actions

#### Update Drivers

Trigger the driver to update from the latest release on GitHub, regardless of
the current version.

#### Add Generators

Adds a **Kohler Generator** driver for every generator on the account that
doesn't have one, and binds it. The driver does this on its own after sign-in
and for each generator added to the account later. A Kohler Generator driver you
delete isn't added back on its own; run Add Generators to bring it back. Any
Kohler Generator drivers in this driver's room that aren't bound are used first.
Each driver is named after its generator, and follows it when it is renamed in
the KOHLER app unless that driver's **Auto Rename Driver** property is Off.

A driver whose generator is no longer on the account is renamed with
` - REMOVED FROM KOHLER`; copy any programming from it and delete it. If the
generator comes back to the account, the next Add Generators restores the name.

#### Refresh Generators

Re-reads the account right away, picking up new generators, new names and
changed details.

#### Reconnect

Signs in to KOHLER again with the email and password entered.

#### Reset Driver

> ⚠️ This will reset all connection bindings and the Account Connected variable,
> and delete any programming associated with them.

Signs out and removes all generator connections, then signs in again and
rediscovers the account from scratch.

**Parameters:**

- **Are You Sure?** \[ **_No_** | Yes \] - Confirmation to reset the driver.

## Connections

### `{Generator Name}` (provider, dynamic)

One per generator on the account, created once signed in, with binding class
`KOHLER_GENERATOR`. Bind each to a **Kohler Generator** driver; **Add
Generators** does this for you.

> **Note:** `{Generator Name}` is the generator's name in the KOHLER app.

## Programming Reference

### Variables

| Variable          | Type    | Description                                                                  |
| ----------------- | ------- | ---------------------------------------------------------------------------- |
| Account Connected | Boolean | Whether the driver is signed in to the account and KOHLER accepts its reads. |

### Events

| Event                | Description                                                                                                                                                  |
| -------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| Account Connected    | Fires when the driver signs in to the KOHLER account, after each driver or controller start too, or when KOHLER accepts its reads again after refusing them. |
| Account Disconnected | Fires when the driver loses its KOHLER sign-in, or KOHLER refuses its reads. Use it to send the integrator a notification.                                   |

### Conditionals

| Conditional               | Description                                                  |
| ------------------------- | ------------------------------------------------------------ |
| KOHLER account connection | Tests whether the account is `Connected` or `Not Connected`. |

### Commands

| Command            | Parameters | Description                                         |
| ------------------ | ---------- | --------------------------------------------------- |
| Refresh Generators | None       | Re-reads every generator on the account right away. |

# <span style="color:#336EE5">Support</span>

If you have any questions or issues integrating this driver with Control4, you
can file an issue on GitHub:

https://github.com/finitelabs/control4-kohler-generators/issues/new

<a href="https://www.buymeacoffee.com/derek.miller" target="_blank"><img src="https://cdn.buymeacoffee.com/buttons/v2/default-yellow.png" alt="Buy Me A Coffee" style="height: 60px !important;width: 217px !important;" ></a>

# <span style="color:#336EE5">Changelog</span>

<!--
Template for a new release entry (copy below the heading, fill in, uncomment):

## v[Version] - YYYY-MM-DD

### Added
- Added

### Fixed
- Fixed

### Changed
- Changed

### Removed
- Removed
-->

## v20261217 - 2026-12-17

### Fixed

- Fixed a Kohler Generator driver you deleted coming back when a generator was
  added to the account.
- Fixed the Prerelease Update Channel installing an older release when a newer
  beta was out.
- Fixed Update Drivers going back to an older release after Update Channel was
  set to Production.
- Fixed a failed driver update leaving the driver file empty or cut short. The
  old driver file now stays in place.

## v20261127 - 2026-11-27

### Added

- Added a Utility power conditional for programming.

### Fixed

- Fixed a generator showing Online with old readings while KOHLER doesn't answer
  the driver's reads. It now shows KOHLER not answering after two Poll
  Intervals.
- Fixed Account Disconnected not firing when KOHLER refuses the driver's reads.
- Fixed a generator's icon in the Control4 app showing Standby after a
  controller restart, until its first reading.
- Fixed a load-shed load named Watts or Percent taking over the Load Watts or
  Load Percent variable, and Load Control off deleting it.
- Fixed a controller restart firing Generator Offline and Generator Online for a
  generator that didn't change.
- Fixed a controller restart firing the Fault contact and Fault variable twice
  for a fault that didn't change.
- Fixed a generator staying online when its Kohler Generators driver is deleted
  or its connection removed.
- Fixed a Poll Interval change while the Kohler Generators driver waits to retry
  KOHLER sending reads before the wait ends.
- Fixed a load-shed load named Control changing the Load Control property.
- Fixed Load Control Off leaving load variables from before a controller
  restart.
- Fixed a generator's Driver Status and its page in the Control4 app naming the
  same state differently.

### Changed

- Changed Account Connected to fire after each driver or controller start too.
- Changed Reset Driver on the Kohler Generators driver to reset its Account
  Connected variable too.
- Changed a load that leaves the generator to log that its variable is kept for
  programming.

### Removed

- Removed Automatic Updates from the Kohler Generator driver. The Kohler
  Generators driver's setting updates both drivers.

## v20261125 - 2026-11-25

### Added

- Added the Kohler Generators and Kohler Generator drivers for KOHLER home
  standby generators
- Added each generator's status, power source and readings in Control4, and its
  state on its icon in the Control4 app
- Added programming for utility outages, the engine running, exercises, faults
  and maintenance
- Added contact outputs, so any driver with a contact input can follow the
  generator
- Added starting an exercise, changing the exercise schedule and switching
  load-shed loads from Control4
- Added a generator page in the Control4 app
