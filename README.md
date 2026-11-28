# FKZ Jump miss helper

SM Plugin for displaying how many units a player missed a jump by.

Default zones can be found in [missedby.cfg](/configs/missedby.cfg).

## Depencies

- MovementAPI
- SM 1.12+
- (Optional) MySQL Database

## Usage / Commands

`sm_miss` / `sm_missedby` - Open the menu.

`sm_miss_export` - Export saved zone.

`sm_miss_import` - Import a zone.

## Database

`addons/sourcemod/configs/databases.cfg`

Example database setup for sqlite:

```json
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
