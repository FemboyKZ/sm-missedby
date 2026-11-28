#include <sourcemod>
#include <sdktools>
#include <clientprefs>
#include <movement>

#pragma semicolon 1
#pragma newdecls required

public Plugin myinfo =
{
    name        = "FKZ Miss Helper",
    author      = "jvnipers",
    description = "Create and manage zones that display how much you missed a jump by.",
    version     = "1.0.7",
    url         = "https://github.com/FemboyKZ/sm-missedby"
};

#define MAX_ZONES_PER_PLAYER 32
#define MAX_ZONES            (MAXPLAYERS * MAX_ZONES_PER_PLAYER + 512)
#define STEAMID_LEN          32
#define MAX_NAME_LEN         64
#define DEFAULTS_PATH        "configs/missedby.cfg"

// Player origin and trace hits sit this far above the actual floor.
#define GROUND_EPSILON       0.03125

#define PLACE_MODE_SNAP_GRID 0
#define PLACE_MODE_SNAP      1    // nearest edge, or corner if close
#define PLACE_MODE_PRECISE   2
#define PLACE_MODE_FEET      3

#define EDGE_PROBE_DIST      8.0    // probe ray half-length
#define EDGE_SEARCH_DIST     512.0
#define EDGE_ITERATIONS      20
#define SNAP_DIRS            16
#define EDGE_SIDE_OFFSET     0.5
#define CORNER_SNAP_DIST     32.0
#define NORMAL_DOT_MIN       0.95    // cos ~18 deg
#define SURFACE_PLANE_TOL    0.5     // farther = a parallel surface

#define WS_CROSS_SIZE        8.0     // half-width
#define WS_CROSS_LIFE        0.97    // just under the 1s timer interval

#define HULL_HALF_WIDTH      16.0
#define TELEPORT_SLACK       20.0    // in-air duck shifts origin 9u
#define TICK_GAP_TOL         1.0     // origin shouldn't move between ticks
#define MAX_MISS_DIST        150.0
#define NAME_PROMPT_TIMEOUT  30.0
#define MAX_COORD            16384.0
#define MAX_MAP_KEY_LEN      96    // MySQL map column
#define DB_RETRY_INTERVAL    30.0

#define OBS_MODE_IN_EYE      4
#define OBS_MODE_CHASE       5

// ===== Zone store =====

int       g_iZoneId[MAX_ZONES];
char      g_sZoneName[MAX_ZONES][MAX_NAME_LEN];
float     g_fZoneP0[MAX_ZONES][2];
float     g_fZoneP1[MAX_ZONES][2];
float     g_fZoneP2[MAX_ZONES][2];
float     g_fZoneThreshZ[MAX_ZONES];
bool      g_bZoneHasP2[MAX_ZONES];
bool      g_bZoneThreshDown[MAX_ZONES];
bool      g_bZoneIsDefault[MAX_ZONES];
int       g_iZoneOwner[MAX_ZONES];    // -1 = default
int       g_iZoneCount;

// OnPlayerRunCmdPost scratch, too big for the stack.
int       g_iHitZone[MAX_ZONES];
float     g_fHitDist[MAX_ZONES];
float     g_fHitStart[MAX_ZONES][3];
float     g_fHitEnd[MAX_ZONES][3];

// ===== Cookies =====
Handle    g_hCookieEnable;

bool      g_bEnablePending[MAXPLAYERS + 1];    // toggled before cookies cached

// Keyed by zone DB id to survive slot reindexing.
ArrayList g_hDisabledZones[MAXPLAYERS + 1];
// Results of superseded loads are dropped, so an in-flight load can't undo a toggle.
int       g_iDisabledLoadSerial[MAXPLAYERS + 1];
// Bumped per map, so a previous map's in-flight loads are dropped.
int       g_iMapSerial;

// ===== Per-client state =====
bool      g_bEnable[MAXPLAYERS + 1];
bool      g_bStartAirborne[MAXPLAYERS + 1];
float     g_fStartOrigin[MAXPLAYERS + 1][3];
float     g_fStartSpeed[MAXPLAYERS + 1];
float     g_fEndOrigin[MAXPLAYERS + 1][3];
float     g_fAirStartZ[MAXPLAYERS + 1];    // Z of the last grounded/non-walk tick

// Zone setup workspace
float     g_fWsP0[MAXPLAYERS + 1][2];
float     g_fWsP1[MAXPLAYERS + 1][2];
float     g_fWsP2[MAXPLAYERS + 1][2];
float     g_fWsThreshZ[MAXPLAYERS + 1];
bool      g_bWsThreshDown[MAXPLAYERS + 1];
bool      g_bWsThreshManual[MAXPLAYERS + 1];
bool      g_bWsInProgress[MAXPLAYERS + 1];
// Save clears the workspace only if unedited since.
int       g_iWsRevision[MAXPLAYERS + 1];
int       g_iWsSavedRevision[MAXPLAYERS + 1];
Handle    g_hNamePromptTimer[MAXPLAYERS + 1];    // non-null while awaiting a name
int       g_iPlaceMode[MAXPLAYERS + 1];

// 0=p0, 1=p1, 2=p2, 3=threshz
float     g_fWsPos3D[MAXPLAYERS + 1][4][3];
bool      g_bWsPosSet[MAXPLAYERS + 1][4];
Handle    g_hWsCrossTimer[MAXPLAYERS + 1];

// ===== DB =====
enum DatabaseType
{
    DatabaseType_SQLite = 0,
    DatabaseType_MySQL,
};

Database     g_hDB;
bool         g_bDbReady;
DatabaseType g_eDbType;
char         g_sIgnore[10];

int          g_iBeamModel;
ConVar       g_cvChatPrefix;

// ===== Lifecycle =====
public void OnPluginStart()
{
    RegConsoleCmd("sm_missedby", CmdMissedBy);
    RegConsoleCmd("sm_miss", CmdMissedBy);
    RegConsoleCmd("sm_miss_export", CmdExportZone);
    RegConsoleCmd("sm_miss_import", CmdImportZone);

    AddCommandListener(CmdSayListener, "say");
    AddCommandListener(CmdSayListener, "say_team");

    g_hCookieEnable = RegClientCookie("missedby_enable", "Jump Missedby Helper enabled state", CookieAccess_Private);

    for (int i = 1; i <= MaxClients; i++)
    {
        if (IsClientInGame(i))
            OnClientPutInServer(i);
    }

    DB_Connect();
}

public void OnClientCookiesCached(int client)
{
    if (g_bEnablePending[client])
    {
        g_bEnablePending[client] = false;
        SetClientCookie(client, g_hCookieEnable, g_bEnable[client] ? "1" : "0");
        return;
    }

    char val[4];
    GetClientCookie(client, g_hCookieEnable, val, sizeof(val));
    // Empty = never set = on.
    g_bEnable[client] = !StrEqual(val, "0");
}

public void OnMapStart()
{
    g_iBeamModel = PrecacheModel("materials/sprites/laserbeam.vmt", true);
    g_iZoneCount = 0;
    g_iMapSerial++;

    if (g_bDbReady)
        DB_LoadDefaults();
}

public void OnClientPutInServer(int client)
{
    if (AreClientCookiesCached(client))
        OnClientCookiesCached(client);
    else
        g_bEnable[client] = true;
    delete g_hDisabledZones[client];
    g_hDisabledZones[client] = new ArrayList();
    delete g_hNamePromptTimer[client];
    g_iPlaceMode[client] = PLACE_MODE_SNAP_GRID;
    WsReset(client);
}

void WsReset(int client)
{
    delete g_hWsCrossTimer[client];
    g_bWsInProgress[client]   = false;
    g_fWsThreshZ[client]      = 0.0;
    g_bWsThreshManual[client] = false;
    g_bWsThreshDown[client]   = true;
    for (int i = 0; i < 2; i++)
    {
        g_fWsP0[client][i] = 0.0;
        g_fWsP1[client][i] = 0.0;
        g_fWsP2[client][i] = 0.0;
    }
    for (int i = 0; i < 4; i++)
        g_bWsPosSet[client][i] = false;
}

public void OnClientPostAdminCheck(int client)
{
    if (g_bDbReady && !IsFakeClient(client))
        DB_LoadPlayerZones(client);
}

public void OnClientDisconnect(int client)
{
    delete g_hWsCrossTimer[client];
    delete g_hNamePromptTimer[client];
    delete g_hDisabledZones[client];
    g_bEnablePending[client] = false;
    RemoveClientZones(client);
}

// ===== Database =====

void DB_Connect()
{
    // Retrying can't fix a missing config.
    if (!SQL_CheckConfig("missedby"))
    {
        LogError("No \"missedby\" entry in databases.cfg; zones disabled.");
        return;
    }
    Database.Connect(DB_OnConnect, "missedby");
}

public void DB_OnConnect(Database db, const char[] error, any data)
{
    if (db == null)
    {
        LogError("DB connect failed: %s. Retrying in %.0fs.", error, DB_RETRY_INTERVAL);
        CreateTimer(DB_RETRY_INTERVAL, Timer_DBRetry);
        return;
    }
    g_hDB = db;

    char driver[8];
    g_hDB.Driver.GetIdentifier(driver, sizeof(driver));
    if (StrEqual(driver, "mysql", false))
    {
        g_eDbType = DatabaseType_MySQL;
        g_hDB.SetCharset("utf8mb4");
        strcopy(g_sIgnore, sizeof(g_sIgnore), "IGNORE");
    }
    else
    {
        g_eDbType = DatabaseType_SQLite;
        strcopy(g_sIgnore, sizeof(g_sIgnore), "OR IGNORE");
    }

    g_bDbReady = true;
    DB_CreateTable();
}

public Action Timer_DBRetry(Handle timer)
{
    DB_Connect();
    return Plugin_Stop;
}

void DB_CreateTable()
{
    if (g_eDbType == DatabaseType_MySQL)
    {
        // Key is 96*4 + 64*4 + 32 bytes, under old InnoDB's 767 limit. utf8mb4_bin matches like SQLite.
        g_hDB.Query(DB_OnCreateTable,
                    "CREATE TABLE IF NOT EXISTS Zones ( \
			    id          INT          NOT NULL AUTO_INCREMENT, \
			    map         VARCHAR(96)  NOT NULL, \
			    name        VARCHAR(64)  CHARACTER SET utf8mb4 COLLATE utf8mb4_bin NOT NULL, \
			    steam_id    VARCHAR(32)  CHARACTER SET ascii NOT NULL DEFAULT '', \
			    point0_x    FLOAT        NOT NULL DEFAULT 0, \
			    point0_y    FLOAT        NOT NULL DEFAULT 0, \
			    point1_x    FLOAT        NOT NULL DEFAULT 0, \
			    point1_y    FLOAT        NOT NULL DEFAULT 0, \
			    point2_x    FLOAT        NOT NULL DEFAULT 0, \
			    point2_y    FLOAT        NOT NULL DEFAULT 0, \
			    threshold_z  FLOAT        NOT NULL DEFAULT 0, \
			    has_p2       INT          NOT NULL DEFAULT 1, \
			    thresh_down  INT          NOT NULL DEFAULT 1, \
			    is_default   INT          NOT NULL DEFAULT 0, \
			    PRIMARY KEY (id), \
			    UNIQUE KEY uk_map_name (map, steam_id, name))");
    }
    else
    {
        g_hDB.Query(DB_OnCreateTable,
                    "CREATE TABLE IF NOT EXISTS Zones ( \
			    id          INTEGER PRIMARY KEY AUTOINCREMENT, \
			    map         TEXT    NOT NULL, \
			    name        TEXT    NOT NULL, \
			    steam_id    TEXT    NOT NULL DEFAULT '', \
			    point0_x    REAL    NOT NULL DEFAULT 0, \
			    point0_y    REAL    NOT NULL DEFAULT 0, \
			    point1_x    REAL    NOT NULL DEFAULT 0, \
			    point1_y    REAL    NOT NULL DEFAULT 0, \
			    point2_x    REAL    NOT NULL DEFAULT 0, \
			    point2_y    REAL    NOT NULL DEFAULT 0, \
			    threshold_z  REAL    NOT NULL DEFAULT 0, \
			    has_p2       INTEGER NOT NULL DEFAULT 1, \
			    thresh_down  INTEGER NOT NULL DEFAULT 1, \
			    is_default   INTEGER NOT NULL DEFAULT 0, \
			    UNIQUE(map, steam_id, name))");
    }
}

public void DB_OnCreateTable(Database db, DBResultSet rs, const char[] error, any data)
{
    if (rs == null)
    {
        LogError("DB_CreateTable failed: %s", error);
        return;
    }
    // Older tables used a case/accent-insensitive collation.
    if (g_eDbType == DatabaseType_MySQL)
        g_hDB.Query(DB_OnCheckNameCollation,
                    "SELECT COLLATION_NAME FROM information_schema.COLUMNS \
				 WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'Zones' AND COLUMN_NAME = 'name'");

    g_hDB.Query(DB_OnCreateDisabledTable, g_eDbType == DatabaseType_MySQL
                                              ? "CREATE TABLE IF NOT EXISTS DisabledZones ( \
		    steam_id VARCHAR(32) CHARACTER SET ascii NOT NULL, \
		    zone_id  INT NOT NULL, \
		    PRIMARY KEY (steam_id, zone_id))"
                                              : "CREATE TABLE IF NOT EXISTS DisabledZones ( \
		    steam_id TEXT    NOT NULL, \
		    zone_id  INTEGER NOT NULL, \
		    PRIMARY KEY (steam_id, zone_id))");

    DB_ImportDefaults();
    // OnMapStart's load may predate the import.
    DB_LoadDefaults();
}

public void DB_OnCheckNameCollation(Database db, DBResultSet rs, const char[] error, any data)
{
    if (rs == null)
    {
        LogError("Zone name collation check failed: %s", error);
        return;
    }

    char collation[64];
    if (rs.FetchRow())
        rs.FetchString(0, collation, sizeof(collation));
    if (!StrEqual(collation, "utf8mb4_bin"))
        g_hDB.Query(DB_OnAlterName,
                    "ALTER TABLE Zones MODIFY name VARCHAR(64) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin NOT NULL");
}

public void DB_OnAlterName(Database db, DBResultSet rs, const char[] error, any data)
{
    if (rs == null)
        LogError("Zone name collation update failed: %s", error);
}

public void DB_OnCreateDisabledTable(Database db, DBResultSet rs, const char[] error, any data)
{
    if (rs == null)
        LogError("DisabledZones table creation failed: %s", error);
}

void DB_ImportDefaults()
{
    char path[PLATFORM_MAX_PATH];
    BuildPath(Path_SM, path, sizeof(path), DEFAULTS_PATH);

    if (!FileExists(path))
        return;

    KeyValues kv = new KeyValues("MissedByDefaults");
    if (!kv.ImportFromFile(path))
    {
        delete kv;
        return;
    }

    // Per map, so servers sharing a DB keep each other's defaults.
    Transaction txn = new Transaction();

    if (kv.GotoFirstSubKey())
    {
        do
        {
            char mapName[PLATFORM_MAX_PATH];
            kv.GetSectionName(mapName, sizeof(mapName));
            if (!IsValidMapKey(mapName))
            {
                LogError("Skipping defaults for %s: map name too long.", mapName);
                continue;
            }

            char escapedMap[PLATFORM_MAX_PATH * 2 + 1];
            g_hDB.Escape(mapName, escapedMap, sizeof(escapedMap));

            // Mark, upsert (unmarks), sweep: ids stay stable so disabled lists survive.
            char query[1024];
            FormatEx(query, sizeof(query),
                     "UPDATE Zones SET is_default = 2 WHERE is_default = 1 AND map = '%s'", escapedMap);
            txn.AddQuery(query);

            if (kv.GotoFirstSubKey())
            {
                do
                {
                    char zoneName[MAX_NAME_LEN];
                    kv.GetSectionName(zoneName, sizeof(zoneName));
                    if (!IsValidZoneName(zoneName))
                    {
                        LogError("Skipping default zone \"%s\" on %s: invalid name.", zoneName, mapName);
                        continue;
                    }

                    char escapedName[MAX_NAME_LEN * 2 + 1];
                    g_hDB.Escape(zoneName, escapedName, sizeof(escapedName));

                    float p0x = kv.GetFloat("point0_x");
                    float p0y = kv.GetFloat("point0_y");
                    float p1x = kv.GetFloat("point1_x");
                    float p1y = kv.GetFloat("point1_y");
                    float p2x = kv.GetFloat("point2_x");
                    float p2y = kv.GetFloat("point2_y");
                    float tz  = kv.GetFloat("threshold_z");
                    int   hp2 = kv.GetNum("has_p2", 1);
                    int   tdn = kv.GetNum("thresh_down", 1);

                    FormatEx(query, sizeof(query),
                             "UPDATE Zones SET point0_x = %f, point0_y = %f, point1_x = %f, point1_y = %f, \
						        point2_x = %f, point2_y = %f, threshold_z = %f, has_p2 = %d, thresh_down = %d, \
						        is_default = 1 \
						 WHERE map = '%s' AND steam_id = '' AND name = '%s'",
                             p0x, p0y, p1x, p1y, p2x, p2y, tz, hp2, tdn, escapedMap, escapedName);
                    txn.AddQuery(query);

                    FormatEx(query, sizeof(query),
                             "INSERT %s INTO Zones \
						    (map, name, steam_id, point0_x, point0_y, point1_x, point1_y, \
						     point2_x, point2_y, threshold_z, has_p2, thresh_down, is_default) \
						 VALUES ('%s', '%s', '', %f, %f, %f, %f, %f, %f, %f, %d, %d, 1)",
                             g_sIgnore, escapedMap, escapedName,
                             p0x, p0y, p1x, p1y, p2x, p2y, tz, hp2, tdn);
                    txn.AddQuery(query);
                }
                while (kv.GotoNextKey());

                kv.GoBack();
            }

            FormatEx(query, sizeof(query),
                     "DELETE FROM DisabledZones WHERE zone_id IN \
				  (SELECT id FROM Zones WHERE is_default = 2 AND map = '%s')",
                     escapedMap);
            txn.AddQuery(query);
            FormatEx(query, sizeof(query),
                     "DELETE FROM Zones WHERE is_default = 2 AND map = '%s'", escapedMap);
            txn.AddQuery(query);
        }
        while (kv.GotoNextKey());
    }

    delete kv;

    g_hDB.Execute(txn, _, DB_OnImportDefaultsFailed);
}

public void DB_OnImportDefaultsFailed(Database db, any data, int numQueries, const char[] error, int failIndex, any[] queryData)
{
    LogError("DB_ImportDefaults failed at query %d: %s", failIndex, error);
}

// Display name, so workshop updates keep zones.
void GetMapKey(char[] buffer, int maxlen)
{
    char fullMap[PLATFORM_MAX_PATH];
    GetCurrentMap(fullMap, sizeof(fullMap));
    if (!GetMapDisplayName(fullMap, buffer, maxlen))
        strcopy(buffer, maxlen, fullMap);
}

void DB_LoadDefaults()
{
    char mapName[PLATFORM_MAX_PATH], fullMap[PLATFORM_MAX_PATH];
    GetMapKey(mapName, sizeof(mapName));
    GetCurrentMap(fullMap, sizeof(fullMap));

    char escapedMap[PLATFORM_MAX_PATH * 2 + 1];
    g_hDB.Escape(mapName, escapedMap, sizeof(escapedMap));

    char query[1024];
    // Migrate rows keyed by the full workshop path. Rows the IGNORE skipped duplicate a
    // display-name row, which is the one in use, so they're dropped.
    if (!StrEqual(mapName, fullMap) && IsValidMapKey(mapName))
    {
        char escapedFull[PLATFORM_MAX_PATH * 2 + 1];
        g_hDB.Escape(fullMap, escapedFull, sizeof(escapedFull));

        Transaction txn = new Transaction();
        FormatEx(query, sizeof(query), "UPDATE %s Zones SET map = '%s' WHERE map = '%s'",
                 g_sIgnore, escapedMap, escapedFull);
        txn.AddQuery(query);
        FormatEx(query, sizeof(query),
                 "DELETE FROM DisabledZones WHERE zone_id IN (SELECT id FROM Zones WHERE map = '%s')",
                 escapedFull);
        txn.AddQuery(query);
        FormatEx(query, sizeof(query), "DELETE FROM Zones WHERE map = '%s'", escapedFull);
        txn.AddQuery(query);
        g_hDB.Execute(txn, _, DB_OnMigrateMapKeyFailed);
    }

    FormatEx(query, sizeof(query),
             "SELECT id, name, point0_x, point0_y, point1_x, point1_y, \
		        point2_x, point2_y, threshold_z, has_p2, thresh_down, is_default \
		 FROM Zones WHERE map = '%s' AND is_default = 1 ORDER BY name ASC",
             escapedMap);

    g_hDB.Query(DB_OnLoadDefaults, query, g_iMapSerial);
}

public void DB_OnMigrateMapKeyFailed(Database db, any data, int numQueries, const char[] error, int failIndex, any[] queryData)
{
    LogError("Map key migration failed at query %d: %s", failIndex, error);
}

public void DB_OnLoadDefaults(Database db, DBResultSet rs, const char[] error, any mapSerial)
{
    if (rs == null)
    {
        LogError("DB_LoadDefaults failed: %s", error);
        return;
    }
    if (mapSerial != g_iMapSerial)
        return;

    RemoveDefaultZones();

    while (rs.FetchRow() && g_iZoneCount < MAX_ZONES)
    {
        int i        = g_iZoneCount;
        g_iZoneId[i] = rs.FetchInt(0);
        rs.FetchString(1, g_sZoneName[i], MAX_NAME_LEN);
        g_fZoneP0[i][0]      = rs.FetchFloat(2);
        g_fZoneP0[i][1]      = rs.FetchFloat(3);
        g_fZoneP1[i][0]      = rs.FetchFloat(4);
        g_fZoneP1[i][1]      = rs.FetchFloat(5);
        g_fZoneP2[i][0]      = rs.FetchFloat(6);
        g_fZoneP2[i][1]      = rs.FetchFloat(7);
        g_fZoneThreshZ[i]    = rs.FetchFloat(8);
        g_bZoneHasP2[i]      = rs.FetchInt(9) != 0;
        g_bZoneThreshDown[i] = rs.FetchInt(10) != 0;
        g_bZoneIsDefault[i]  = true;
        g_iZoneOwner[i]      = -1;
        g_iZoneCount++;
    }

    for (int c = 1; c <= MaxClients; c++)
    {
        if (IsClientInGame(c) && !IsFakeClient(c) && IsClientAuthorized(c))
            DB_LoadPlayerZones(c);
    }
}

void DB_LoadPlayerZones(int client)
{
    char steamId[STEAMID_LEN];
    if (!GetClientAuthId(client, AuthId_Steam2, steamId, sizeof(steamId)))
        return;

    char mapName[PLATFORM_MAX_PATH];
    GetMapKey(mapName, sizeof(mapName));

    char escapedMap[PLATFORM_MAX_PATH * 2 + 1];
    char escapedSteam[STEAMID_LEN * 2 + 1];
    g_hDB.Escape(mapName, escapedMap, sizeof(escapedMap));
    g_hDB.Escape(steamId, escapedSteam, sizeof(escapedSteam));

    char query[512];
    FormatEx(query, sizeof(query),
             "SELECT id, name, point0_x, point0_y, point1_x, point1_y, \
		        point2_x, point2_y, threshold_z, has_p2, thresh_down, is_default \
		 FROM Zones WHERE map = '%s' AND steam_id = '%s' ORDER BY name ASC LIMIT %d",
             escapedMap, escapedSteam, MAX_ZONES_PER_PLAYER);
    DataPack pack = new DataPack();
    pack.WriteCell(GetClientUserId(client));
    pack.WriteCell(g_iMapSerial);
    g_hDB.Query(DB_OnLoadPlayerZones, query, pack);

    DB_LoadDisabledZones(client, escapedSteam, escapedMap);
}

void DB_LoadDisabledZones(int client, const char[] escapedSteam, const char[] escapedMap)
{
    char query[512];
    FormatEx(query, sizeof(query),
             "SELECT d.zone_id FROM DisabledZones d JOIN Zones z ON z.id = d.zone_id \
		 WHERE d.steam_id = '%s' AND z.map = '%s'",
             escapedSteam, escapedMap);

    DataPack pack = new DataPack();
    pack.WriteCell(GetClientUserId(client));
    pack.WriteCell(g_iMapSerial);
    pack.WriteCell(++g_iDisabledLoadSerial[client]);
    g_hDB.Query(DB_OnLoadDisabledZones, query, pack);
}

public void DB_OnLoadDisabledZones(Database db, DBResultSet rs, const char[] error, DataPack pack)
{
    pack.Reset();
    int client     = GetClientOfUserId(pack.ReadCell());
    int mapSerial  = pack.ReadCell();
    int loadSerial = pack.ReadCell();
    delete pack;

    if (rs == null)
    {
        LogError("DB_LoadDisabledZones failed: %s", error);
        return;
    }
    if (client == 0 || g_hDisabledZones[client] == null || mapSerial != g_iMapSerial
        || loadSerial != g_iDisabledLoadSerial[client])
        return;

    g_hDisabledZones[client].Clear();
    while (rs.FetchRow())
        g_hDisabledZones[client].Push(rs.FetchInt(0));
}

void DB_SetZoneDisabled(int client, int zoneId, bool disabled)
{
    char steamId[STEAMID_LEN];
    if (!g_bDbReady || !GetClientAuthId(client, AuthId_Steam2, steamId, sizeof(steamId)))
        return;

    char escapedSteam[STEAMID_LEN * 2 + 1];
    g_hDB.Escape(steamId, escapedSteam, sizeof(escapedSteam));

    char query[256];
    if (disabled)
        FormatEx(query, sizeof(query), "INSERT %s INTO DisabledZones (steam_id, zone_id) VALUES ('%s', %d)",
                 g_sIgnore, escapedSteam, zoneId);
    else
        FormatEx(query, sizeof(query), "DELETE FROM DisabledZones WHERE steam_id = '%s' AND zone_id = %d",
                 escapedSteam, zoneId);
    g_hDB.Query(DB_OnSetZoneDisabled, query);

    // Supersedes in-flight loads; queued after the write, so it reads it back.
    char mapName[PLATFORM_MAX_PATH], escapedMap[PLATFORM_MAX_PATH * 2 + 1];
    GetMapKey(mapName, sizeof(mapName));
    g_hDB.Escape(mapName, escapedMap, sizeof(escapedMap));
    DB_LoadDisabledZones(client, escapedSteam, escapedMap);
}

public void DB_OnSetZoneDisabled(Database db, DBResultSet rs, const char[] error, any data)
{
    if (rs == null)
        LogError("DB_SetZoneDisabled failed: %s", error);
}

public void DB_OnLoadPlayerZones(Database db, DBResultSet rs, const char[] error, DataPack pack)
{
    pack.Reset();
    int client    = GetClientOfUserId(pack.ReadCell());
    int mapSerial = pack.ReadCell();
    delete pack;

    if (rs == null)
    {
        LogError("DB_LoadPlayerZones failed: %s", error);
        return;
    }
    if (client == 0 || mapSerial != g_iMapSerial)
        return;

    RemoveClientZones(client);

    while (rs.FetchRow() && g_iZoneCount < MAX_ZONES)
    {
        int i        = g_iZoneCount;
        g_iZoneId[i] = rs.FetchInt(0);
        rs.FetchString(1, g_sZoneName[i], MAX_NAME_LEN);
        g_fZoneP0[i][0]      = rs.FetchFloat(2);
        g_fZoneP0[i][1]      = rs.FetchFloat(3);
        g_fZoneP1[i][0]      = rs.FetchFloat(4);
        g_fZoneP1[i][1]      = rs.FetchFloat(5);
        g_fZoneP2[i][0]      = rs.FetchFloat(6);
        g_fZoneP2[i][1]      = rs.FetchFloat(7);
        g_fZoneThreshZ[i]    = rs.FetchFloat(8);
        g_bZoneHasP2[i]      = rs.FetchInt(9) != 0;
        g_bZoneThreshDown[i] = rs.FetchInt(10) != 0;
        g_bZoneIsDefault[i]  = rs.FetchInt(11) != 0;
        g_iZoneOwner[i]      = client;
        g_iZoneCount++;
    }
}

// Portable upsert that keeps the row id.
bool DB_SaveZone(int client, const char[] name, const float p0[2], const float p1[2], const float p2[2],
                 float threshZ, bool hasP2, bool threshDown, SQLTxnSuccess onSuccess)
{
    if (!g_bDbReady)
    {
        PrintToChatPrefixed(client, "{darkred}Database unavailable.");
        return false;
    }

    // Empty steam_id is the defaults' namespace.
    char steamId[STEAMID_LEN];
    if (!GetClientAuthId(client, AuthId_Steam2, steamId, sizeof(steamId)))
    {
        PrintToChatPrefixed(client, "{darkred}Steam ID not verified yet. Try again shortly.");
        return false;
    }

    // DB matches names exactly; reuse the stored spelling.
    char saveName[MAX_NAME_LEN];
    strcopy(saveName, sizeof(saveName), name);
    int  owned  = 0;
    bool exists = false;
    for (int i = 0; i < g_iZoneCount; i++)
    {
        if (g_iZoneOwner[i] != client)
            continue;
        owned++;
        if (StrEqual(g_sZoneName[i], name, false))
        {
            strcopy(saveName, sizeof(saveName), g_sZoneName[i]);
            exists = true;
        }
    }
    if (!exists && owned >= MAX_ZONES_PER_PLAYER)
    {
        PrintToChatPrefixed(client, "{darkred}Zone limit reached ({purple}%d{darkred}). Delete one first.",
                            MAX_ZONES_PER_PLAYER);
        return false;
    }

    char mapName[PLATFORM_MAX_PATH];
    GetMapKey(mapName, sizeof(mapName));
    if (!IsValidMapKey(mapName))
    {
        PrintToChatPrefixed(client, "{darkred}Map name too long to save zones.");
        return false;
    }

    char escapedMap[PLATFORM_MAX_PATH * 2 + 1];
    char escapedName[MAX_NAME_LEN * 2 + 1];
    char escapedSteam[STEAMID_LEN * 2 + 1];
    g_hDB.Escape(mapName, escapedMap, sizeof(escapedMap));
    g_hDB.Escape(saveName, escapedName, sizeof(escapedName));
    g_hDB.Escape(steamId, escapedSteam, sizeof(escapedSteam));

    int  hasP2Num    = hasP2 ? 1 : 0;
    int  threshDnNum = threshDown ? 1 : 0;

    char update[1024];
    FormatEx(update, sizeof(update),
             "UPDATE Zones SET point0_x = %f, point0_y = %f, point1_x = %f, point1_y = %f, \
		        point2_x = %f, point2_y = %f, threshold_z = %f, has_p2 = %d, thresh_down = %d \
		 WHERE map = '%s' AND steam_id = '%s' AND name = '%s'",
             p0[0], p0[1], p1[0], p1[1], p2[0], p2[1], threshZ, hasP2Num, threshDnNum,
             escapedMap, escapedSteam, escapedName);

    char insert[1024];
    FormatEx(insert, sizeof(insert),
             "INSERT %s INTO Zones (map, steam_id, name, point0_x, point0_y, point1_x, point1_y, \
		                          point2_x, point2_y, threshold_z, has_p2, thresh_down) \
		 VALUES ('%s', '%s', '%s', %f, %f, %f, %f, %f, %f, %f, %d, %d)",
             g_sIgnore,
             escapedMap, escapedSteam, escapedName,
             p0[0], p0[1], p1[0], p1[1], p2[0], p2[1], threshZ, hasP2Num, threshDnNum);

    Transaction txn = new Transaction();
    txn.AddQuery(update);
    txn.AddQuery(insert);
    g_hDB.Execute(txn, onSuccess, DB_OnSaveZoneFailed, GetClientUserId(client));
    return true;
}

public void DB_OnSaveWorkspace(Database db, any userid, int numQueries, DBResultSet[] results, any[] queryData)
{
    int client = GetClientOfUserId(userid);
    if (client == 0)
        return;

    if (g_iWsRevision[client] == g_iWsSavedRevision[client])
        WsReset(client);
    PrintToChatPrefixed(client, "{default}Zone saved.");
    DB_LoadPlayerZones(client);
}

public void DB_OnSaveImport(Database db, any userid, int numQueries, DBResultSet[] results, any[] queryData)
{
    int client = GetClientOfUserId(userid);
    if (client == 0)
        return;

    PrintToChatPrefixed(client, "{default}Zone saved.");
    DB_LoadPlayerZones(client);
}

public void DB_OnSaveZoneFailed(Database db, any userid, int numQueries, const char[] error, int failIndex, any[] queryData)
{
    LogError("DB_SaveZone failed: %s", error);
    int client = GetClientOfUserId(userid);
    if (client != 0)
        PrintToChatPrefixed(client, "{darkred}Save failed. Check server log.");
}

void DB_DeleteZone(int client, int zoneIdx)
{
    if (!g_bDbReady || zoneIdx < 0 || zoneIdx >= g_iZoneCount)
        return;

    char        query[128];
    Transaction txn = new Transaction();
    FormatEx(query, sizeof(query), "DELETE FROM DisabledZones WHERE zone_id = %d", g_iZoneId[zoneIdx]);
    txn.AddQuery(query);
    FormatEx(query, sizeof(query), "DELETE FROM Zones WHERE id = %d", g_iZoneId[zoneIdx]);
    txn.AddQuery(query);
    g_hDB.Execute(txn, DB_OnDeleteZone, DB_OnDeleteZoneFailed, GetClientUserId(client));
}

public void DB_OnDeleteZone(Database db, any userid, int numQueries, DBResultSet[] results, any[] queryData)
{
    int client = GetClientOfUserId(userid);
    if (client == 0)
        return;

    PrintToChatPrefixed(client, "{default}Zone deleted.");
    DB_LoadPlayerZones(client);
}

public void DB_OnDeleteZoneFailed(Database db, any userid, int numQueries, const char[] error, int failIndex, any[] queryData)
{
    LogError("DB_DeleteZone failed: %s", error);
    int client = GetClientOfUserId(userid);
    if (client != 0)
        PrintToChatPrefixed(client, "{darkred}Delete failed. Check server log.");
}

// ===== Commands =====
public Action CmdMissedBy(int client, int args)
{
    if (client == 0)
        return Plugin_Handled;
    OpenMainMenu(client);
    return Plugin_Handled;
}

public Action CmdSayListener(int client, const char[] command, int argc)
{
    if (g_hNamePromptTimer[client] == null)
        return Plugin_Continue;

    char raw[256], text[MAX_NAME_LEN];
    GetCmdArgString(raw, sizeof(raw));
    StripQuotes(raw);
    TrimString(raw);
    CopyZoneName(text, sizeof(text), raw);

    // Let chat commands through.
    if (text[0] == '!' || text[0] == '/')
        return Plugin_Continue;

    if (StrEqual(text, "cancel", false))
    {
        delete g_hNamePromptTimer[client];
        PrintToChatPrefixed(client, "{default}Save cancelled.");
        OpenSetupMenu(client);
        return Plugin_Stop;
    }

    if (!IsValidZoneName(text))
    {
        PrintToChatPrefixed(client, "{darkred}Name cannot be empty or contain ; or \". Type a name:");
        return Plugin_Stop;
    }

    delete g_hNamePromptTimer[client];
    g_iWsSavedRevision[client] = g_iWsRevision[client];
    if (!DB_SaveZone(client, text, g_fWsP0[client], g_fWsP1[client], g_fWsP2[client], g_fWsThreshZ[client],
                     g_bWsPosSet[client][2], g_bWsThreshDown[client], DB_OnSaveWorkspace))
        OpenSetupMenu(client);

    return Plugin_Stop;
}

public Action Timer_NamePrompt(Handle timer, int userid)
{
    int client = GetClientOfUserId(userid);
    if (client == 0)
        return Plugin_Stop;

    g_hNamePromptTimer[client] = null;
    PrintToChatPrefixed(client, "{darkred}Save timed out. Use {purple}Save as...{darkred} again.");
    return Plugin_Stop;
}

// Truncation can split a multibyte char or leave a trailing space (MySQL ignores it).
void CopyZoneName(char[] dest, int maxlen, const char[] src)
{
    strcopy(dest, maxlen, src);
    int len = strlen(dest);
    int i   = len - 1;
    while (i > 0 && (dest[i] & 0xC0) == 0x80)
        i--;
    if (i >= 0 && IsCharMB(dest[i]) > len - i)
        dest[i] = '\0';
    TrimString(dest);
}

// INSERT IGNORE would silently truncate an over-long map key.
bool IsValidMapKey(const char[] map)
{
    return g_eDbType != DatabaseType_MySQL || strlen(map) <= MAX_MAP_KEY_LEN;
}

// Also rejects NaN.
bool IsValidCoord(float v)
{
    return FloatAbs(v) <= MAX_COORD;
}

// ';' and '"' break exports; control chars are colour codes.
bool IsValidZoneName(const char[] name)
{
    if (name[0] == '\0')
        return false;
    for (int i = 0; name[i] != '\0'; i++)
    {
        if (name[i] < 0x20 || name[i] == 0x7F || name[i] == ';' || name[i] == '"')
            return false;
    }
    return true;
}

// ===== Menus =====
void OpenMainMenu(int client)
{
    Menu menu = new Menu(MenuHandler_Main);
    menu.SetTitle("Missed By");

    char toggleLabel[48];
    FormatEx(toggleLabel, sizeof(toggleLabel), "Helper: %s", g_bEnable[client] ? "ON" : "OFF");
    menu.AddItem("toggle", toggleLabel);

    menu.AddItem("zones", "Zones");

    menu.AddItem("", "---", ITEMDRAW_DISABLED);
    menu.AddItem("setup", g_bWsInProgress[client] ? "Continue Zone Setup..." : "New Zone Setup");

    menu.Display(client, MENU_TIME_FOREVER);
}

public int MenuHandler_Main(Menu menu, MenuAction action, int client, int param2)
{
    if (action == MenuAction_Select)
    {
        char info[8];
        menu.GetItem(param2, info, sizeof(info));

        if (StrEqual(info, "toggle"))
        {
            g_bEnable[client] = !g_bEnable[client];
            if (AreClientCookiesCached(client))
                SetClientCookie(client, g_hCookieEnable, g_bEnable[client] ? "1" : "0");
            else
                g_bEnablePending[client] = true;
            PrintToChatPrefixed(client, g_bEnable[client] ? "{default}Jump Miss Helper: {green}ON"
                                                          : "{default}Jump Miss Helper: {darkred}OFF");
            OpenMainMenu(client);
        }
        else if (StrEqual(info, "zones"))
        {
            OpenZonesMenu(client);
        }
        else if (StrEqual(info, "setup"))
        {
            OpenSetupMenu(client);
        }
    }
    else if (action == MenuAction_End)
    {
        delete menu;
    }
    return 0;
}

void OpenZonesMenu(int client, int firstItem = 0)
{
    Menu menu = new Menu(MenuHandler_Zones);
    menu.SetTitle("Zones");
    menu.ExitBackButton = true;

    bool anyZone        = false;
    bool anyCustom      = false;
    for (int i = 0; i < g_iZoneCount; i++)
    {
        if (g_iZoneOwner[i] != -1 && g_iZoneOwner[i] != client)
            continue;
        anyZone = true;
        if (!g_bZoneIsDefault[i])
            anyCustom = true;
        char label[MAX_NAME_LEN + 16];
        char info[16];
        FormatEx(info, sizeof(info), "z%d", g_iZoneId[i]);
        FormatEx(label, sizeof(label), "%s%s  [%s]",
                 g_bZoneIsDefault[i] ? "[D] " : "",
                 g_sZoneName[i],
                 IsZoneDisabled(client, i) ? "OFF" : "ON");
        menu.AddItem(info, label);
    }
    if (!anyZone)
        menu.AddItem("", "No zones for this map", ITEMDRAW_DISABLED);

    if (anyCustom)
    {
        menu.AddItem("", "---", ITEMDRAW_DISABLED);
        menu.AddItem("delete", "Delete a zone...");
    }

    menu.DisplayAt(client, firstItem, MENU_TIME_FOREVER);
}

public int MenuHandler_Zones(Menu menu, MenuAction action, int client, int param2)
{
    if (action == MenuAction_Select)
    {
        char info[16];
        menu.GetItem(param2, info, sizeof(info));

        if (info[0] == 'z')
        {
            int idx = FindZoneById(StringToInt(info[1]));
            if (idx != -1)
            {
                bool nowOff = !IsZoneDisabled(client, idx);
                SetZoneDisabled(client, idx, nowOff);
                DB_SetZoneDisabled(client, g_iZoneId[idx], nowOff);
                PrintToChatPrefixed(client, nowOff ? "{default}%s{purple}%s{default}: {darkred}OFF" : "{default}%s{purple}%s{default}: {green}ON",
                                    g_bZoneIsDefault[idx] ? "Default zone " : "Zone ", g_sZoneName[idx]);
                if (!nowOff)
                    FlashZone(client, idx);
            }
            OpenZonesMenu(client, menu.Selection);
        }
        else if (StrEqual(info, "delete"))
        {
            OpenDeleteListMenu(client);
            return 0;
        }
    }
    else if (action == MenuAction_Cancel)
    {
        if (param2 == MenuCancel_ExitBack)
            OpenMainMenu(client);
    }
    else if (action == MenuAction_End)
    {
        delete menu;
    }
    return 0;
}

void OpenDeleteListMenu(int client)
{
    Menu menu = new Menu(MenuHandler_DeleteList);
    menu.SetTitle("Delete which zone?");
    menu.ExitBackButton = true;

    bool any            = false;
    for (int i = 0; i < g_iZoneCount; i++)
    {
        if (g_bZoneIsDefault[i] || g_iZoneOwner[i] != client)
            continue;
        any = true;
        char info[16];
        FormatEx(info, sizeof(info), "d%d", g_iZoneId[i]);
        menu.AddItem(info, g_sZoneName[i]);
    }
    if (!any)
        menu.AddItem("", "No custom zones to delete", ITEMDRAW_DISABLED);
    menu.Display(client, MENU_TIME_FOREVER);
}

public int MenuHandler_DeleteList(Menu menu, MenuAction action, int client, int param2)
{
    if (action == MenuAction_Select)
    {
        char info[16];
        menu.GetItem(param2, info, sizeof(info));
        if (info[0] == 'd')
        {
            int idx = FindZoneById(StringToInt(info[1]));
            if (IsOwnCustomZone(client, idx))
            {
                OpenDeleteConfirmMenu(client, idx);
                return 0;
            }
        }
        OpenZonesMenu(client);
    }
    else if (action == MenuAction_Cancel)
    {
        if (param2 == MenuCancel_ExitBack)
            OpenZonesMenu(client);
    }
    else if (action == MenuAction_End)
    {
        delete menu;
    }
    return 0;
}

void OpenDeleteConfirmMenu(int client, int zoneIdx)
{
    Menu menu = new Menu(MenuHandler_DeleteConfirm);
    char title[MAX_NAME_LEN + 24];
    FormatEx(title, sizeof(title), "Delete \"%s\"?", g_sZoneName[zoneIdx]);
    menu.SetTitle(title);
    menu.ExitBackButton = true;

    char info[16];
    FormatEx(info, sizeof(info), "y%d", g_iZoneId[zoneIdx]);
    menu.AddItem(info, "Yes, delete");
    menu.AddItem("no", "No, cancel");

    menu.Display(client, MENU_TIME_FOREVER);
}

public int MenuHandler_DeleteConfirm(Menu menu, MenuAction action, int client, int param2)
{
    if (action == MenuAction_Select)
    {
        char info[16];
        menu.GetItem(param2, info, sizeof(info));

        if (info[0] == 'y')
        {
            int idx = FindZoneById(StringToInt(info[1]));
            if (IsOwnCustomZone(client, idx))
            {
                DB_DeleteZone(client, idx);
            }
            else
            {
                PrintToChatPrefixed(client, "{darkred}Zone no longer exists.");
                OpenZonesMenu(client);
            }
        }
        else
        {
            OpenZonesMenu(client);
        }
    }
    else if (action == MenuAction_Cancel)
    {
        if (param2 == MenuCancel_ExitBack)
            OpenZonesMenu(client);
    }
    else if (action == MenuAction_End)
    {
        delete menu;
    }
    return 0;
}

void OpenSetupMenu(int client)
{
    Menu menu = new Menu(MenuHandler_Setup);
    menu.SetTitle("Zone Setup\n \nAim at surface. P0/P1/P2 = XY. P2 optional.");

    char modeLabel[48];
    char modeName[16];
    if (g_iPlaceMode[client] == PLACE_MODE_SNAP_GRID) strcopy(modeName, sizeof(modeName), "Grid");
    else if (g_iPlaceMode[client] == PLACE_MODE_SNAP) strcopy(modeName, sizeof(modeName), "Snap");
    else if (g_iPlaceMode[client] == PLACE_MODE_PRECISE) strcopy(modeName, sizeof(modeName), "Precise");
    else strcopy(modeName, sizeof(modeName), "Feet");
    FormatEx(modeLabel, sizeof(modeLabel), "Mode: %s", modeName);
    menu.AddItem("mode", modeLabel);

    menu.AddItem("", "---", ITEMDRAW_DISABLED);

    char label[64];

    if (g_bWsPosSet[client][0])
        FormatEx(label, sizeof(label), "Set Point 0  (%.1f, %.1f)",
                 g_fWsP0[client][0], g_fWsP0[client][1]);
    else
        strcopy(label, sizeof(label), "Set Point 0  (not set)");
    menu.AddItem("p0", label);

    if (g_bWsPosSet[client][1])
        FormatEx(label, sizeof(label), "Set Point 1 / apex  (%.1f, %.1f)",
                 g_fWsP1[client][0], g_fWsP1[client][1]);
    else
        strcopy(label, sizeof(label), "Set Point 1 / apex  (not set)");
    menu.AddItem("p1", label);

    if (g_bWsPosSet[client][2])
        FormatEx(label, sizeof(label), "Set Point 2 (optional)  (%.1f, %.1f)",
                 g_fWsP2[client][0], g_fWsP2[client][1]);
    else
        strcopy(label, sizeof(label), "Set Point 2 (optional)  (not set)");
    menu.AddItem("p2", label);

    if (g_bWsPosSet[client][2])
        menu.AddItem("p2clear", "  Clear Point 2");

    if (g_bWsPosSet[client][3])
        FormatEx(label, sizeof(label), "Set Crossing Z  (%.5f%s)", g_fWsThreshZ[client],
                 g_bWsThreshManual[client] ? ", manual" : "");
    else
        strcopy(label, sizeof(label), "Set Crossing Z  (not set)");
    menu.AddItem("threshz", label);

    FormatEx(label, sizeof(label), "Direction: %s",
             g_bWsThreshDown[client] ? "Downward (default)" : "Upward");
    menu.AddItem("threshdir", label);

    menu.AddItem("", "---", ITEMDRAW_DISABLED);
    menu.AddItem("saveas", "Save as...");
    menu.AddItem("back", "Back");

    menu.Display(client, MENU_TIME_FOREVER);
}

public int MenuHandler_Setup(Menu menu, MenuAction action, int client, int param2)
{
    if (action == MenuAction_Select)
    {
        char info[16];
        menu.GetItem(param2, info, sizeof(info));

        if (StrEqual(info, "back"))
        {
            OpenMainMenu(client);
        }
        else if (StrEqual(info, "mode"))
        {
            if (g_iPlaceMode[client] == PLACE_MODE_SNAP_GRID) g_iPlaceMode[client] = PLACE_MODE_SNAP;
            else if (g_iPlaceMode[client] == PLACE_MODE_SNAP) g_iPlaceMode[client] = PLACE_MODE_PRECISE;
            else if (g_iPlaceMode[client] == PLACE_MODE_PRECISE) g_iPlaceMode[client] = PLACE_MODE_FEET;
            else g_iPlaceMode[client] = PLACE_MODE_SNAP_GRID;
            OpenSetupMenu(client);
        }
        else if (StrEqual(info, "saveas"))
        {
            if (!g_bWsPosSet[client][0] || !g_bWsPosSet[client][1])
            {
                PrintToChatPrefixed(client, "{darkred}Set Point 0 and Point 1 first.");
                OpenSetupMenu(client);
            }
            else if (!g_bDbReady)
            {
                PrintToChatPrefixed(client, "{darkred}Database unavailable.");
                OpenSetupMenu(client);
            }
            else
            {
                delete g_hNamePromptTimer[client];
                g_hNamePromptTimer[client] = CreateTimer(NAME_PROMPT_TIMEOUT, Timer_NamePrompt,
                                                         GetClientUserId(client));
                PrintToChatPrefixed(client,
                                    "{default}Type zone name in chat within %.0fs, or {purple}cancel{default}:",
                                    NAME_PROMPT_TIMEOUT);
            }
        }
        else if (StrEqual(info, "p2clear"))
        {
            g_bWsPosSet[client][2]   = false;
            g_fWsP2[client][0]       = 0.0;
            g_fWsP2[client][1]       = 0.0;
            g_fWsPos3D[client][2][0] = 0.0;
            g_fWsPos3D[client][2][1] = 0.0;
            g_fWsPos3D[client][2][2] = 0.0;
            g_iWsRevision[client]++;
            WsCrossStart(client);
            PrintToChatPrefixed(client, "{default}P2 cleared.");
            OpenSetupMenu(client);
        }
        else if (StrEqual(info, "threshdir"))
        {
            g_bWsThreshDown[client] = !g_bWsThreshDown[client];
            g_iWsRevision[client]++;
            PrintToChatPrefixed(client, "{default}Threshold direction: {purple}%s",
                                g_bWsThreshDown[client] ? "Downward" : "Upward");
            OpenSetupMenu(client);
        }
        else
        {
            // p0, p1, p2, threshz
            PlaceWorkspacePoint(client, info);
        }
    }
    else if (action == MenuAction_End)
    {
        delete menu;
    }
    return 0;
}

// ===== Crosshair placement =====

// MASK_PLAYERSOLID so player clips count as surfaces.
bool TracePlayerSolid(const float start[3], const float end[3], float hitPt[3], float norm[3])
{
    Handle h  = TR_TraceRayFilterEx(start, end, MASK_PLAYERSOLID, RayType_EndPoint,
                                    TraceEntityFilterPlayers);
    bool   ok = TR_DidHit(h) && !TR_StartSolid(h);
    if (ok)
    {
        TR_GetEndPosition(hitPt, h);
        TR_GetPlaneNormal(h, norm);
    }
    delete h;
    return ok;
}

bool GetCrosshairHit(int client, float hitPos[3], float hitNorm[3])
{
    float eyePos[3], eyeAng[3], aimDir[3];
    GetClientEyePosition(client, eyePos);
    GetClientEyeAngles(client, eyeAng);
    GetAngleVectors(eyeAng, aimDir, NULL_VECTOR, NULL_VECTOR);

    float endPos[3];
    endPos[0] = eyePos[0] + aimDir[0] * 8192.0;
    endPos[1] = eyePos[1] + aimDir[1] * 8192.0;
    endPos[2] = eyePos[2] + aimDir[2] * 8192.0;

    return TracePlayerSolid(eyePos, endPos, hitPos, hitNorm);
}

// Short ray through testPos along -normal; true if it hits a surface matching refNorm.
bool ProbeOnSurface(const float testPos[3], const float normal[3], const float refNorm[3])
{
    float start[3], end[3];
    start[0] = testPos[0] + normal[0] * EDGE_PROBE_DIST;
    start[1] = testPos[1] + normal[1] * EDGE_PROBE_DIST;
    start[2] = testPos[2] + normal[2] * EDGE_PROBE_DIST;
    end[0]   = testPos[0] - normal[0] * EDGE_PROBE_DIST;
    end[1]   = testPos[1] - normal[1] * EDGE_PROBE_DIST;
    end[2]   = testPos[2] - normal[2] * EDGE_PROBE_DIST;

    float hitPt[3], norm[3];
    if (!TracePlayerSolid(start, end, hitPt, norm) || GetVectorDotProduct(norm, refNorm) < NORMAL_DOT_MIN)
        return false;

    float offset[3];
    SubtractVectors(hitPt, testPos, offset);
    return FloatAbs(GetVectorDotProduct(offset, normal)) <= SURFACE_PLANE_TOL;
}

void GetSurfaceTangents(const float normal[3], float tA[3], float tB[3])
{
    float ref[3];
    if (FloatAbs(normal[2]) < 0.99)
    {
        ref[0] = 0.0;
        ref[1] = 0.0;
        ref[2] = 1.0;
    }
    else
    {
        ref[0] = 1.0;
        ref[1] = 0.0;
        ref[2] = 0.0;
    }
    GetVectorCrossProduct(ref, normal, tA);
    NormalizeVector(tA, tA);
    GetVectorCrossProduct(normal, tA, tB);
    NormalizeVector(tB, tB);
}

// -1.0 if the surface continues past EDGE_SEARCH_DIST.
float SurfaceExtent(const float start[3], const float normal[3], const float stepDir[3])
{
    float farPos[3];
    farPos[0] = start[0] + stepDir[0] * EDGE_SEARCH_DIST;
    farPos[1] = start[1] + stepDir[1] * EDGE_SEARCH_DIST;
    farPos[2] = start[2] + stepDir[2] * EDGE_SEARCH_DIST;

    if (ProbeOnSurface(farPos, normal, normal))
        return -1.0;

    float lo = 0.0, hi = EDGE_SEARCH_DIST;
    for (int iter = 0; iter < EDGE_ITERATIONS; iter++)
    {
        float mid = (lo + hi) * 0.5;
        float testPos[3];
        testPos[0] = start[0] + stepDir[0] * mid;
        testPos[1] = start[1] + stepDir[1] * mid;
        testPos[2] = start[2] + stepDir[2] * mid;
        if (ProbeOnSurface(testPos, normal, normal))
            lo = mid;
        else
            hi = mid;
    }
    return lo;
}

bool FindNearestEdge(const float hitPos[3], const float normal[3], float result[3], float outDir[3])
{
    float tA[3], tB[3];
    GetSurfaceTangents(normal, tA, tB);

    float bestDist = EDGE_SEARCH_DIST + 1.0;
    bool  found    = false;

    for (int d = 0; d < SNAP_DIRS; d++)
    {
        float angle = float(d) * (6.283185 / float(SNAP_DIRS));
        float stepDir[3];
        stepDir[0] = Cosine(angle) * tA[0] + Sine(angle) * tB[0];
        stepDir[1] = Cosine(angle) * tA[1] + Sine(angle) * tB[1];
        stepDir[2] = Cosine(angle) * tA[2] + Sine(angle) * tB[2];

        float dist = SurfaceExtent(hitPos, normal, stepDir);
        if (dist >= 0.0 && dist < bestDist)
        {
            bestDist = dist;
            for (int i = 0; i < 3; i++)
            {
                result[i] = hitPos[i] + stepDir[i] * dist;
                outDir[i] = stepDir[i];
            }
            found = true;
        }
    }

    return found;
}

// Plane of the face bounding the surface at edgePos: concave probe above the surface, then convex below it.
bool FindBoundingPlane(const float edgePos[3], const float normal[3], const float dir[3],
                       float faceNorm[3], float &faceDist)
{
    for (int pass = 0; pass < 2; pass++)
    {
        float lift = (pass == 0) ? EDGE_SIDE_OFFSET : -EDGE_SIDE_OFFSET;
        float inner[3], outer[3], hitPt[3];
        for (int i = 0; i < 3; i++)
        {
            inner[i] = edgePos[i] + normal[i] * lift - dir[i];
            outer[i] = edgePos[i] + normal[i] * lift + dir[i] * EDGE_PROBE_DIST;
        }

        bool hit = (pass == 0) ? TracePlayerSolid(inner, outer, hitPt, faceNorm)
                               : TracePlayerSolid(outer, inner, hitPt, faceNorm);
        if (!hit || FloatAbs(GetVectorDotProduct(faceNorm, normal)) >= NORMAL_DOT_MIN)
            continue;

        // Trace endpoints stop GROUND_EPSILON short of the plane.
        faceDist = GetVectorDotProduct(hitPt, faceNorm) - GROUND_EPSILON;

        // Reject unrelated geometry near the edge.
        if (FloatAbs(GetVectorDotProduct(edgePos, faceNorm) - faceDist) <= 1.0)
            return true;
    }
    return false;
}

bool IntersectPlanes(const float n1[3], float d1, const float n2[3], float d2,
                     const float n3[3], float d3, float result[3])
{
    float c23[3], c31[3], c12[3];
    GetVectorCrossProduct(n2, n3, c23);
    GetVectorCrossProduct(n3, n1, c31);
    GetVectorCrossProduct(n1, n2, c12);

    float denom = GetVectorDotProduct(n1, c23);
    if (FloatAbs(denom) < 0.05)
        return false;

    for (int i = 0; i < 3; i++)
        result[i] = (d1 * c23[i] + d2 * c31[i] + d3 * c12[i]) / denom;
    return true;
}

// Intersects brush planes, so off-grid edges/corners are exact.
bool SnapToEdgeOrCorner(const float hitPos[3], const float normal[3], float result[3])
{
    float edgePos[3], dir[3];
    if (!FindNearestEdge(hitPos, normal, edgePos, dir))
        return false;

    float sideNorm[3], sideDist;
    if (!FindBoundingPlane(edgePos, normal, dir, sideNorm, sideDist))
    {
        for (int i = 0; i < 3; i++)
            result[i] = edgePos[i];
        return true;
    }

    // Closest point on the edge line to hitPos.
    float surfDist = GetVectorDotProduct(hitPos, normal);
    float c        = GetVectorDotProduct(normal, sideNorm);
    float t        = (GetVectorDotProduct(hitPos, sideNorm) - sideDist) / (1.0 - c * c);
    for (int i = 0; i < 3; i++)
        result[i] = hitPos[i] - (sideNorm[i] - c * normal[i]) * t;

    float edgeDir[3];
    GetVectorCrossProduct(normal, sideNorm, edgeDir);
    NormalizeVector(edgeDir, edgeDir);

    // Inset 1u so the walk doesn't graze the side face.
    float inset[3];
    for (int i = 0; i < 3; i++)
        inset[i] = result[i] - dir[i];

    float bestDist = CORNER_SNAP_DIST;
    float best[3];
    bool  found = false;

    for (int s = 0; s < 2; s++)
    {
        float walkDir[3];
        for (int i = 0; i < 3; i++)
            walkDir[i] = (s == 0) ? edgeDir[i] : -edgeDir[i];

        float len = SurfaceExtent(inset, normal, walkDir);
        if (len < 0.0)
            continue;

        float endPos[3], corner[3];
        for (int i = 0; i < 3; i++)
            endPos[i] = inset[i] + walkDir[i] * len;

        float endNorm[3], endDist;
        if (!FindBoundingPlane(endPos, normal, walkDir, endNorm, endDist)
            || !IntersectPlanes(normal, surfDist, sideNorm, sideDist, endNorm, endDist, corner))
            continue;

        float dist = GetVectorDistance(hitPos, corner);
        if (dist <= bestDist)
        {
            bestDist = dist;
            for (int i = 0; i < 3; i++)
                best[i] = corner[i];
            found = true;
        }
    }

    if (found)
    {
        for (int i = 0; i < 3; i++)
            result[i] = best[i];
    }
    return true;
}

void PlaceWorkspacePoint(int client, const char[] point)
{
    float placePos[3];

    if (g_iPlaceMode[client] == PLACE_MODE_FEET)
    {
        GetClientAbsOrigin(client, placePos);
    }
    else
    {
        float hitPos[3], hitNorm[3];
        if (!GetCrosshairHit(client, hitPos, hitNorm))
        {
            PrintToChatPrefixed(client, "{darkred}No surface in crosshair.");
            OpenSetupMenu(client);
            return;
        }

        placePos[0] = hitPos[0];
        placePos[1] = hitPos[1];
        placePos[2] = hitPos[2];

        if (g_iPlaceMode[client] == PLACE_MODE_SNAP_GRID)
        {
            // Not Z: crossing Z already subtracts GROUND_EPSILON.
            placePos[0] = RoundToNearest(placePos[0]) * 1.0;
            placePos[1] = RoundToNearest(placePos[1]) * 1.0;
        }
        else if (g_iPlaceMode[client] == PLACE_MODE_SNAP)
        {
            if (!SnapToEdgeOrCorner(hitPos, hitNorm, placePos))
            {
                PrintToChatPrefixed(client,
                                    "{darkred}No edge found within search range. Using raw crosshair point.");
            }
        }
    }

    float autoThreshZ = placePos[2] - GROUND_EPSILON;

    if (StrEqual(point, "p0"))
    {
        g_fWsP0[client][0]       = placePos[0];
        g_fWsP0[client][1]       = placePos[1];
        g_fWsPos3D[client][0][0] = placePos[0];
        g_fWsPos3D[client][0][1] = placePos[1];
        g_fWsPos3D[client][0][2] = placePos[2];
        g_bWsPosSet[client][0]   = true;
        g_bWsInProgress[client]  = true;
        PrintToChatPrefixed(client, "{default}P0: [{purple}%.3f, %.3f{default}]", placePos[0], placePos[1]);
    }
    else if (StrEqual(point, "p1"))
    {
        g_fWsP1[client][0]       = placePos[0];
        g_fWsP1[client][1]       = placePos[1];
        g_fWsPos3D[client][1][0] = placePos[0];
        g_fWsPos3D[client][1][1] = placePos[1];
        g_fWsPos3D[client][1][2] = placePos[2];
        g_bWsPosSet[client][1]   = true;
        g_bWsInProgress[client]  = true;
        PrintToChatPrefixed(client, "{default}P1: [{purple}%.3f, %.3f{default}]", placePos[0], placePos[1]);
    }
    else if (StrEqual(point, "p2"))
    {
        g_fWsP2[client][0]       = placePos[0];
        g_fWsP2[client][1]       = placePos[1];
        g_fWsPos3D[client][2][0] = placePos[0];
        g_fWsPos3D[client][2][1] = placePos[1];
        g_fWsPos3D[client][2][2] = placePos[2];
        g_bWsPosSet[client][2]   = true;
        g_bWsInProgress[client]  = true;
        PrintToChatPrefixed(client, "{default}P2: [{purple}%.3f, %.3f{default}]", placePos[0], placePos[1]);
    }
    else if (StrEqual(point, "threshz"))
    {
        g_bWsThreshManual[client] = true;
        g_bWsInProgress[client]   = true;
        PrintToChatPrefixed(client, "{default}Crossing Z override: {purple}%.5f", autoThreshZ);
    }

    // Auto Z: P1, else P0; never P2.
    if (StrEqual(point, "threshz"))
        SetWsThreshZ(client, placePos);
    else if (!g_bWsThreshManual[client] && g_bWsPosSet[client][1])
        SetWsThreshZ(client, g_fWsPos3D[client][1]);
    else if (!g_bWsThreshManual[client] && g_bWsPosSet[client][0])
        SetWsThreshZ(client, g_fWsPos3D[client][0]);

    g_iWsRevision[client]++;
    WsCrossStart(client);
    OpenSetupMenu(client);
}

void SetWsThreshZ(int client, const float pos[3])
{
    g_fWsThreshZ[client]     = pos[2] - GROUND_EPSILON;
    g_fWsPos3D[client][3][0] = pos[0];
    g_fWsPos3D[client][3][1] = pos[1];
    g_fWsPos3D[client][3][2] = g_fWsThreshZ[client];
    g_bWsPosSet[client][3]   = true;
}

// ===== Detection =====
public Action OnPlayerRunCmd(int client, int &buttons, int &impulse, float vel[3],
                      float angles[3], int &weapon, int &subtype, int &cmdnum, int &tickcount,
                      int &seed, int mouse[2])
{
    // Grounded starts are stairs/slopes.
    g_bStartAirborne[client] = IsPlayerAlive(client)
                            && GetEntityMoveType(client) == MOVETYPE_WALK
                            && !(GetEntityFlags(client) & FL_ONGROUND);
    GetClientAbsOrigin(client, g_fStartOrigin[client]);
    if (!g_bStartAirborne[client])
    {
        g_fAirStartZ[client] = g_fStartOrigin[client][2];
    }
    else
    {
        g_fStartSpeed[client] = GetAbsSpeed(client);
        // Teleported between ticks: the air phase restarts here.
        if (GetVectorDistance(g_fStartOrigin[client], g_fEndOrigin[client]) > TICK_GAP_TOL)
            g_fAirStartZ[client] = g_fStartOrigin[client][2];
    }
    return Plugin_Continue;
}

public void OnPlayerRunCmdPost(int client, int buttons, int impulse, const float vel[3],
                        const float angles[3], int weapon, int subtype, int cmdnum, int tickcount,
                        int seed, const int mouse[2])
{
    GetClientAbsOrigin(client, g_fEndOrigin[client]);
    if (!g_bStartAirborne[client] || !IsPlayerAlive(client) || GetEntityMoveType(client) != MOVETYPE_WALK)
        return;

    // Farther than velocity allows = teleported mid-tick.
    float baseVel[3];
    GetEntPropVector(client, Prop_Data, "m_vecBaseVelocity", baseVel);
    float endSpeed = GetAbsSpeed(client);
    float maxSpeed = g_fStartSpeed[client] > endSpeed ? g_fStartSpeed[client] : endSpeed;
    float maxDist  = (maxSpeed + GetVectorLength(baseVel)) * GetTickInterval() + TELEPORT_SLACK;
    if (GetVectorDistance(g_fStartOrigin[client], g_fEndOrigin[client]) > maxDist)
    {
        g_fAirStartZ[client] = g_fEndOrigin[client][2];
        return;
    }

    float startZ = g_fStartOrigin[client][2];
    float endZ   = g_fEndOrigin[client][2];

    // Once per runner, viewer-independent; most ticks cross nothing and stop here.
    int   hits   = 0;
    for (int z = 0; z < g_iZoneCount; z++)
    {
        if (ComputeZoneMiss(client, z, startZ, endZ, g_fHitDist[hits], g_fHitStart[hits], g_fHitEnd[hits]))
            g_iHitZone[hits++] = z;
    }
    if (hits == 0)
        return;

    // m_bDucking is mid-transition, still on the standing hull.
    char duckStr[16];
    strcopy(duckStr, sizeof(duckStr), GetEntProp(client, Prop_Send, "m_bDucked") ? "ducked" : "standing");

    // Runner and their spectators, each against their own active zones.
    for (int viewer = 1; viewer <= MaxClients; viewer++)
    {
        if (!IsClientInGame(viewer) || IsFakeClient(viewer) || !g_bEnable[viewer])
            continue;
        if (viewer != client && GetObserverTarget(viewer) != client)
            continue;

        for (int i = 0; i < hits; i++)
        {
            int z = g_iHitZone[i];
            if (!IsZoneActiveFor(viewer, z))
                continue;

            if (viewer == client)
                PrintToChatPrefixed(viewer,
                                    "{purple}You{default} were {darkred}%.2f {default}away from {purple}%s{default}! (%s)",
                                    g_fHitDist[i], g_sZoneName[z], duckStr);
            else
                PrintToChatPrefixed(viewer,
                                    "{purple}%N{default} was {darkred}%.2f {default}away from {purple}%s{default}! (%s)",
                                    client, g_fHitDist[i], g_sZoneName[z], duckStr);
            DrawMissBeam(viewer, g_fHitStart[i], g_fHitEnd[i], g_fHitDist[i]);
        }
    }
}

// Free roam keeps a stale target.
int GetObserverTarget(int client)
{
    int mode = GetEntProp(client, Prop_Send, "m_iObserverMode");
    if (mode != OBS_MODE_IN_EYE && mode != OBS_MODE_CHASE)
        return -1;
    return GetEntPropEnt(client, Prop_Send, "m_hObserverTarget");
}

float GetAbsSpeed(int client)
{
    float vel[3];
    GetEntPropVector(client, Prop_Data, "m_vecAbsVelocity", vel);
    return GetVectorLength(vel);
}

// Menus store DB ids; slot indices shift while a menu is open.
int FindZoneById(int id)
{
    for (int i = 0; i < g_iZoneCount; i++)
    {
        if (g_iZoneId[i] == id)
            return i;
    }
    return -1;
}

bool IsOwnCustomZone(int client, int z)
{
    return z != -1 && !g_bZoneIsDefault[z] && g_iZoneOwner[z] == client;
}

bool IsZoneActiveFor(int viewer, int z)
{
    if (!g_bZoneIsDefault[z] && g_iZoneOwner[z] != viewer)
        return false;
    return !IsZoneDisabled(viewer, z);
}

bool IsZoneDisabled(int client, int z)
{
    if (g_hDisabledZones[client] == null)
        return false;
    return g_hDisabledZones[client].FindValue(g_iZoneId[z]) != -1;
}

void SetZoneDisabled(int client, int z, bool disabled)
{
    if (g_hDisabledZones[client] == null)
        g_hDisabledZones[client] = new ArrayList();

    int idx = g_hDisabledZones[client].FindValue(g_iZoneId[z]);
    if (disabled)
    {
        if (idx == -1)
            g_hDisabledZones[client].Push(g_iZoneId[z]);
    }
    else if (idx != -1)
    {
        g_hDisabledZones[client].Erase(idx);
    }
}

// True if the last tick crossed the threshold within MAX_MISS_DIST of the zone edge.
bool ComputeZoneMiss(int client, int z, float startZ, float endZ,
                     float &distance, float originStart[3], float originEnd[3])
{
    // Air phase must start on the near side, else a jump from below that peaks past counts.
    float thresh    = g_fZoneThreshZ[z];
    float airStartZ = g_fAirStartZ[client];
    if (g_bZoneThreshDown[z])
    {
        if (endZ > thresh || startZ <= thresh || airStartZ <= thresh)
            return false;
    }
    else
    {
        if (endZ < thresh || startZ >= thresh || airStartZ >= thresh)
            return false;
    }

    float t;
    if (FloatAbs(startZ - endZ) < 0.001)
        t = 1.0;
    else
        t = (startZ - thresh) / (startZ - endZ);

    // Hull square at the crossing plane; its distance to the nearest zone edge is the miss.
    float center[2];
    center[0]   = g_fStartOrigin[client][0] + t * (g_fEndOrigin[client][0] - g_fStartOrigin[client][0]);
    center[1]   = g_fStartOrigin[client][1] + t * (g_fEndOrigin[client][1] - g_fStartOrigin[client][1]);

    float bestD = 999999.0;
    float bestHull[2], bestTarget[2];

    ConsiderSegment(center, g_fZoneP0[z], g_fZoneP1[z], bestD, bestHull, bestTarget);
    if (g_bZoneHasP2[z])
        ConsiderSegment(center, g_fZoneP2[z], g_fZoneP1[z], bestD, bestHull, bestTarget);

    if (bestD > MAX_MISS_DIST)
        return false;

    distance       = bestD;
    originStart[0] = bestHull[0];
    originStart[1] = bestHull[1];
    originStart[2] = g_fZoneThreshZ[z];
    originEnd[0]   = bestTarget[0];
    originEnd[1]   = bestTarget[1];
    originEnd[2]   = g_fZoneThreshZ[z];
    return true;
}

// ===== Chat =====

char g_sChatTags[][] = {
    "{default}", "{teamcolor}", "{red}", "{lightred}", "{darkred}", "{bluegrey}",
    "{blue}", "{darkblue}", "{purple}", "{orchid}", "{yellow}", "{gold}",
    "{lightgreen}", "{green}", "{lime}", "{grey}", "{grey2}"
};

char g_sChatCodes[][] = {
    "\x01", "\x03", "\x07", "\x0F", "\x02", "\x0A",
    "\x0B", "\x0C", "\x03", "\x0E", "\x09", "\x10",
    "\x05", "\x04", "\x06", "\x08", "\x0D"
};

void ReplaceChatTags(char[] buffer, int size)
{
    for (int i = 0; i < sizeof(g_sChatTags); i++)
        ReplaceString(buffer, size, g_sChatTags[i], g_sChatCodes[i], false);
}

// Tags replaced before args, so names print as typed.
void PrintToChatPrefixed(int client, const char[] format, any...)
{
    // DB callbacks can land while the client is reconnecting on map change.
    if (!IsClientInGame(client))
        return;

    char prefix[64], fmt[256], buffer[512];
    // Lazy: gokz-core may load after this plugin.
    if (g_cvChatPrefix == null)
        g_cvChatPrefix = FindConVar("gokz_chat_prefix");
    if (g_cvChatPrefix != null)
        g_cvChatPrefix.GetString(prefix, sizeof(prefix));
    ReplaceChatTags(prefix, sizeof(prefix));

    strcopy(fmt, sizeof(fmt), format);
    ReplaceChatTags(fmt, sizeof(fmt));
    VFormat(buffer, sizeof(buffer), fmt, 3);
    PrintToChat(client, " \x01%s%s", prefix, buffer);
}

// ===== Helpers =====

// Square-to-segment distance: 0 if they overlap, else min of corners-to-segment and endpoints-to-square.
void ConsiderSegment(const float center[2], const float a[2], const float b[2],
                     float &bestD, float bestHull[2], float bestTarget[2])
{
    float hit[2];
    if (SegmentHitsHull(center, a, b, hit))
    {
        ConsiderPair(hit, hit, bestD, bestHull, bestTarget);
        return;
    }

    float corner[2], cp[2];
    for (int c = 0; c < 4; c++)
    {
        corner[0] = center[0] + ((c & 1) ? HULL_HALF_WIDTH : -HULL_HALF_WIDTH);
        corner[1] = center[1] + ((c & 2) ? HULL_HALF_WIDTH : -HULL_HALF_WIDTH);
        ClosestPointOnSegment2D(corner, a, b, cp);
        ConsiderPair(corner, cp, bestD, bestHull, bestTarget);
    }

    ConsiderEndpoint(center, a, bestD, bestHull, bestTarget);
    ConsiderEndpoint(center, b, bestD, bestHull, bestTarget);
}

void ConsiderEndpoint(const float center[2], const float p[2],
                      float &bestD, float bestHull[2], float bestTarget[2])
{
    float hullPt[2];
    for (int i = 0; i < 2; i++)
    {
        float lo  = center[i] - HULL_HALF_WIDTH;
        float hi  = center[i] + HULL_HALF_WIDTH;
        hullPt[i] = p[i] < lo ? lo : (p[i] > hi ? hi : p[i]);
    }
    ConsiderPair(hullPt, p, bestD, bestHull, bestTarget);
}

void ConsiderPair(const float hullPt[2], const float target[2],
                  float &bestD, float bestHull[2], float bestTarget[2])
{
    float dx = target[0] - hullPt[0];
    float dy = target[1] - hullPt[1];
    float d  = SquareRoot(dx * dx + dy * dy);
    if (d < bestD)
    {
        bestD      = d;
        bestHull   = hullPt;
        bestTarget = target;
    }
}

// Liang-Barsky clip; hit is where the segment enters the square.
bool SegmentHitsHull(const float center[2], const float a[2], const float b[2], float hit[2])
{
    float t0 = 0.0, t1 = 1.0;
    for (int i = 0; i < 2; i++)
    {
        float d  = b[i] - a[i];
        float lo = center[i] - HULL_HALF_WIDTH - a[i];
        float hi = center[i] + HULL_HALF_WIDTH - a[i];
        if (d == 0.0)
        {
            if (lo > 0.0 || hi < 0.0)
                return false;
            continue;
        }

        float ta = lo / d, tb = hi / d;
        if (ta > tb)
        {
            float tmp = ta;
            ta        = tb;
            tb        = tmp;
        }
        if (ta > t0)
            t0 = ta;
        if (tb < t1)
            t1 = tb;
        if (t0 > t1)
            return false;
    }

    hit[0] = a[0] + t0 * (b[0] - a[0]);
    hit[1] = a[1] + t0 * (b[1] - a[1]);
    return true;
}

float ClosestPointOnSegment2D(const float p[2], const float a[2], const float b[2], float out[2])
{
    float dx     = b[0] - a[0];
    float dy     = b[1] - a[1];
    float len_sq = dx * dx + dy * dy;
    float param  = -1.0;

    if (len_sq != 0.0)
        param = ((p[0] - a[0]) * dx + (p[1] - a[1]) * dy) / len_sq;

    if (param < 0.0)
    {
        out[0] = a[0];
        out[1] = a[1];
    }
    else if (param > 1.0)
    {
        out[0] = b[0];
        out[1] = b[1];
    }
    else
    {
        out[0] = a[0] + param * dx;
        out[1] = a[1] + param * dy;
    }

    float rx = p[0] - out[0];
    float ry = p[1] - out[1];
    return SquareRoot(rx * rx + ry * ry);
}

void MeasureBeam(int client, float start[3], float end[3], float life, float width,
                 int r, int g, int b)
{
    TE_Start("BeamPoints");
    TE_WriteNum("m_nModelIndex", g_iBeamModel);
    TE_WriteNum("m_nHaloIndex", 0);
    TE_WriteNum("m_nStartFrame", 0);
    TE_WriteNum("m_nFrameRate", 0);
    TE_WriteFloat("m_fLife", life);
    TE_WriteFloat("m_fWidth", width);
    TE_WriteFloat("m_fEndWidth", width);
    TE_WriteNum("m_nFadeLength", 0);
    TE_WriteFloat("m_fAmplitude", 0.0);
    TE_WriteNum("m_nSpeed", 0);
    TE_WriteNum("r", r);
    TE_WriteNum("g", g);
    TE_WriteNum("b", b);
    TE_WriteNum("a", 255);
    TE_WriteNum("m_nFlags", 0);
    TE_WriteVector("m_vecStartPoint", start);
    TE_WriteVector("m_vecEndPoint", end);

    int clients[1];
    clients[0] = client;
    TE_Send(clients, 1, 0.0);
}

// Pillars keep it readable from any angle, including top-down.
void DrawMissBeam(int client, float land[3], float target[3], float distance)
{
    float frac = distance / 100.0;
    if (frac > 1.0)
        frac = 1.0;
    int   r    = RoundToNearest(40.0 + 215.0 * frac);
    int   g    = RoundToNearest(255.0 - 215.0 * frac);
    int   b    = 40;

    float life = 5.0;

    MeasureBeam(client, land, target, life, 0.45, r, g, b);

    float landTop[3], targetTop[3];
    landTop = land;
    landTop[2] += 28.0;
    targetTop = target;
    targetTop[2] += 28.0;
    MeasureBeam(client, land, landTop, life, 0.35, r, g, b);
    MeasureBeam(client, target, targetTop, life, 0.35, 0, 255, 0);
}

// ===== Zone flash (on selection) =====

void FlashZone(int client, int zoneIdx)
{
    float drawZ = g_fZoneThreshZ[zoneIdx];
    float p0[3], p1[3], p2[3];
    p0[0]      = g_fZoneP0[zoneIdx][0];
    p0[1]      = g_fZoneP0[zoneIdx][1];
    p0[2]      = drawZ;
    p1[0]      = g_fZoneP1[zoneIdx][0];
    p1[1]      = g_fZoneP1[zoneIdx][1];
    p1[2]      = drawZ;
    p2[0]      = g_fZoneP2[zoneIdx][0];
    p2[1]      = g_fZoneP2[zoneIdx][1];
    p2[2]      = drawZ;

    float life = 5.0;
    WsCrossBeams(client, p0, life, 0, 255, 0);
    WsCrossBeams(client, p1, life, 255, 255, 0);
    MeasureBeam(client, p0, p1, life, 0.15, 180, 180, 180);
    if (g_bZoneHasP2[zoneIdx])
    {
        WsCrossBeams(client, p2, life, 255, 0, 0);
        MeasureBeam(client, p2, p1, life, 0.15, 180, 180, 180);
    }
}

// ===== Workspace cross markers =====

void WsCrossStart(int client)
{
    if (g_hWsCrossTimer[client] != null)
        return;
    g_hWsCrossTimer[client] = CreateTimer(1.0, Timer_WsCross, GetClientUserId(client), TIMER_REPEAT);
    WsCrossDraw(client);
}

public Action Timer_WsCross(Handle timer, int userid)
{
    int client = GetClientOfUserId(userid);
    if (client == 0)
        return Plugin_Stop;
    WsCrossDraw(client);
    return Plugin_Continue;
}

void WsCrossDraw(int client)
{
    // p0=green, p1=yellow, p2=red, threshz=cyan
    static const int cr[4] = { 0, 255, 255, 0 };
    static const int cg[4] = { 255, 255, 0, 255 };
    static const int cb[4] = { 0, 0, 0, 255 };

    for (int i = 0; i < 4; i++)
    {
        if (!g_bWsPosSet[client][i])
            continue;
        float pos[3];
        pos[0] = g_fWsPos3D[client][i][0];
        pos[1] = g_fWsPos3D[client][i][1];
        pos[2] = g_fWsPos3D[client][i][2];
        WsCrossBeams(client, pos, WS_CROSS_LIFE, cr[i], cg[i], cb[i]);
    }

    // Segments drawn at the pair's midpoint Z.
    if (g_bWsPosSet[client][0] && g_bWsPosSet[client][1])
    {
        float a[3], b[3];
        a[0] = g_fWsPos3D[client][0][0];
        a[1] = g_fWsPos3D[client][0][1];
        a[2] = (g_fWsPos3D[client][0][2] + g_fWsPos3D[client][1][2]) * 0.5;
        b[0] = g_fWsPos3D[client][1][0];
        b[1] = g_fWsPos3D[client][1][1];
        b[2] = a[2];
        MeasureBeam(client, a, b, WS_CROSS_LIFE, 0.15, 180, 180, 180);
    }
    if (g_bWsPosSet[client][2] && g_bWsPosSet[client][1])
    {
        float a[3], b[3];
        a[0] = g_fWsPos3D[client][2][0];
        a[1] = g_fWsPos3D[client][2][1];
        a[2] = (g_fWsPos3D[client][2][2] + g_fWsPos3D[client][1][2]) * 0.5;
        b[0] = g_fWsPos3D[client][1][0];
        b[1] = g_fWsPos3D[client][1][1];
        b[2] = a[2];
        MeasureBeam(client, a, b, WS_CROSS_LIFE, 0.15, 180, 180, 180);
    }
}

void WsCrossBeams(int client, float pos[3], float life, int r, int g, int b)
{
    float a0[3], a1[3], a2[3], a3[3];
    a0[0] = pos[0] + WS_CROSS_SIZE;
    a0[1] = pos[1] + WS_CROSS_SIZE;
    a0[2] = pos[2];
    a1[0] = pos[0] - WS_CROSS_SIZE;
    a1[1] = pos[1] - WS_CROSS_SIZE;
    a1[2] = pos[2];
    a2[0] = pos[0] + WS_CROSS_SIZE;
    a2[1] = pos[1] - WS_CROSS_SIZE;
    a2[2] = pos[2];
    a3[0] = pos[0] - WS_CROSS_SIZE;
    a3[1] = pos[1] + WS_CROSS_SIZE;
    a3[2] = pos[2];
    MeasureBeam(client, a0, a1, life, 0.2, r, g, b);
    MeasureBeam(client, a2, a3, life, 0.2, r, g, b);
}

// ===== Per-player zone management =====

void RemoveDefaultZones()
{
    int write = 0;
    for (int read = 0; read < g_iZoneCount; read++)
    {
        if (g_iZoneOwner[read] == -1)
            continue;
        if (write != read)
            CopyZoneSlot(read, write);
        write++;
    }
    g_iZoneCount = write;
}

void RemoveClientZones(int client)
{
    int write = 0;
    for (int read = 0; read < g_iZoneCount; read++)
    {
        if (g_iZoneOwner[read] == client)
            continue;
        if (write != read)
            CopyZoneSlot(read, write);
        write++;
    }
    g_iZoneCount = write;
}

void CopyZoneSlot(int src, int dst)
{
    g_iZoneId[dst] = g_iZoneId[src];
    strcopy(g_sZoneName[dst], MAX_NAME_LEN, g_sZoneName[src]);
    g_fZoneP0[dst][0]      = g_fZoneP0[src][0];
    g_fZoneP0[dst][1]      = g_fZoneP0[src][1];
    g_fZoneP1[dst][0]      = g_fZoneP1[src][0];
    g_fZoneP1[dst][1]      = g_fZoneP1[src][1];
    g_fZoneP2[dst][0]      = g_fZoneP2[src][0];
    g_fZoneP2[dst][1]      = g_fZoneP2[src][1];
    g_fZoneThreshZ[dst]    = g_fZoneThreshZ[src];
    g_bZoneHasP2[dst]      = g_bZoneHasP2[src];
    g_bZoneThreshDown[dst] = g_bZoneThreshDown[src];
    g_bZoneIsDefault[dst]  = g_bZoneIsDefault[src];
    g_iZoneOwner[dst]      = g_iZoneOwner[src];
}

// ===== Export / Import =====
public Action CmdExportZone(int client, int args)
{
    if (client == 0)
        return Plugin_Handled;

    int zoneIdx = -1;
    if (args >= 1)
    {
        // Names can contain spaces.
        char searchName[MAX_NAME_LEN];
        GetCmdArgString(searchName, sizeof(searchName));
        StripQuotes(searchName);
        TrimString(searchName);
        // Own zone wins over a same-named default.
        for (int i = 0; i < g_iZoneCount; i++)
        {
            if (!StrEqual(g_sZoneName[i], searchName, false))
                continue;
            if (g_iZoneOwner[i] == client)
            {
                zoneIdx = i;
                break;
            }
            if (g_iZoneOwner[i] == -1 && zoneIdx < 0)
                zoneIdx = i;
        }
        if (zoneIdx < 0)
        {
            PrintToChatPrefixed(client, "{darkred}Zone {purple}\"%s\" {darkred}not found.", searchName);
            return Plugin_Handled;
        }
    }
    else
    {
        PrintToChatPrefixed(client, "{darkred}Usage: {default}sm_miss_export <zone name>");
        return Plugin_Handled;
    }

    char mapName[PLATFORM_MAX_PATH];
    GetMapKey(mapName, sizeof(mapName));

    char exportStr[1024];
    FormatEx(exportStr, sizeof(exportStr),
             "misszone;1;%s;%s;%f;%f;%f;%f;%f;%f;%f;%d;%d",
             mapName,
             g_sZoneName[zoneIdx],
             g_fZoneP0[zoneIdx][0], g_fZoneP0[zoneIdx][1],
             g_fZoneP1[zoneIdx][0], g_fZoneP1[zoneIdx][1],
             g_fZoneP2[zoneIdx][0], g_fZoneP2[zoneIdx][1],
             g_fZoneThreshZ[zoneIdx],
             g_bZoneHasP2[zoneIdx] ? 1 : 0,
             g_bZoneThreshDown[zoneIdx] ? 1 : 0);

    PrintToConsole(client, "=== Missedby Export ===");
    PrintToConsole(client, "sm_miss_import \"%s\"", exportStr);
    PrintToChatPrefixed(client, "{default}Zone exported to console. Open console to copy.");
    return Plugin_Handled;
}

public Action CmdImportZone(int client, int args)
{
    if (client == 0)
        return Plugin_Handled;

    if (args < 1)
    {
        PrintToChatPrefixed(client, "{darkred}Usage: {purple}sm_miss_import <export_string>");
        return Plugin_Handled;
    }

    char importStr[1024];
    GetCmdArgString(importStr, sizeof(importStr));
    // Must be quoted in console, since ';' separates commands.
    StripQuotes(importStr);

    // misszone;1;map;name;p0x;p0y;p1x;p1y;p2x;p2y;thresh_z;has_p2;thresh_down
    char parts[13][256];
    int  count = ExplodeString(importStr, ";", parts, 13, 256);
    if (count < 13 || !StrEqual(parts[0], "misszone") || !StrEqual(parts[1], "1"))
    {
        PrintToChatPrefixed(client, "{darkred}Invalid import string.");
        return Plugin_Handled;
    }

    // Old exports use the full workshop path.
    char mapName[PLATFORM_MAX_PATH], fullMap[PLATFORM_MAX_PATH];
    GetMapKey(mapName, sizeof(mapName));
    GetCurrentMap(fullMap, sizeof(fullMap));
    if (!StrEqual(parts[2], mapName, false) && !StrEqual(parts[2], fullMap, false))
    {
        PrintToChatPrefixed(client, "{darkred}Zone is for map {purple}%s{darkred}, not current map.", parts[2]);
        return Plugin_Handled;
    }

    char name[MAX_NAME_LEN];
    CopyZoneName(name, sizeof(name), parts[3]);
    if (!IsValidZoneName(name))
    {
        PrintToChatPrefixed(client, "{darkred}Invalid zone name.");
        return Plugin_Handled;
    }

    float p0[2], p1[2], p2[2];
    p0[0]         = StringToFloat(parts[4]);
    p0[1]         = StringToFloat(parts[5]);
    p1[0]         = StringToFloat(parts[6]);
    p1[1]         = StringToFloat(parts[7]);
    p2[0]         = StringToFloat(parts[8]);
    p2[1]         = StringToFloat(parts[9]);
    float threshZ = StringToFloat(parts[10]);

    if (!IsValidCoord(p0[0]) || !IsValidCoord(p0[1]) || !IsValidCoord(p1[0]) || !IsValidCoord(p1[1])
        || !IsValidCoord(p2[0]) || !IsValidCoord(p2[1]) || !IsValidCoord(threshZ))
    {
        PrintToChatPrefixed(client, "{darkred}Invalid coordinates in import string.");
        return Plugin_Handled;
    }

    if (DB_SaveZone(client, name, p0, p1, p2, threshZ,
                    StringToInt(parts[11]) != 0, StringToInt(parts[12]) != 0, DB_OnSaveImport))
        PrintToChatPrefixed(client, "{default}Importing zone {purple}%s{default}...", name);
    return Plugin_Handled;
}
