# FKZ Jump miss helper

SM Plugin for displaying how many units a player missed a jump by.

Default zones can be found in [missedby.cfg](/configs/missedby.cfg).

## Dependencies

- SM 1.12+
- A `missedby` database entry (SQLite or MySQL). Without it no zones load, defaults included.

## Usage / Commands

`sm_miss` / `sm_missedby` - Open the menu.

`sm_miss_export` - Export saved zone.

`sm_miss_import` - Import a zone.

## Database

`addons/sourcemod/configs/databases.cfg`

Example database setup for sqlite:

```text
"Databases"
{
...
    "missedby"
    {
          "driver"      "sqlite"
          "database"    "missedby-sqlite"
    }
}
```
