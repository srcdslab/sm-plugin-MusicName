#pragma newdecls required
#pragma semicolon 1

#include <clientprefs>
#include <multicolors>
#include <sdktools>

public Plugin myinfo =
{
    name = "Music Names",
    author = "koen, .Rushaway",
    description = "Display the name of music in chat",
    version = "1.4.0",
};

// Shortest wait before checking the playing position again (timers tick every 0.1 s)
#define SEGMENT_MIN_WAIT 0.1
// Tolerance on a segment start, so a timer that fires a few ms early still switches
#define SEGMENT_EPSILON  0.05

enum struct Segment
{
    float fStart;
    char sTitle[128];
}

char g_sCurrentSong[256];

bool g_bConfigLoaded = false;
bool g_bDisplay[MAXPLAYERS+1] = {true, ...};
bool g_bLate = false;

Cookie g_cDisplayStyle;

StringMap g_songNames;
StringMap g_songSegments;           // file name -> ArrayList of Segment, sorted by start
StringMap g_fLastPlayedTime;

// Timed file being played: one music file that chains several songs
ArrayList g_aPlayingSegments;       // borrowed from g_songSegments, null when none is tracked
char g_sPlayingFile[PLATFORM_MAX_PATH];
int g_iPlayingSegment = -1;
float g_fAnchorPos;                 // position in the file, in seconds, at g_fAnchorTime
float g_fAnchorTime;
float g_fPlaybackRate = 1.0;
Handle g_hSegmentTimer;

ConVar g_hCVar_CooldownTime;
ConVar g_hCVar_Message;

public void OnPluginStart()
{
    RegConsoleCmd("sm_np",               Command_NowPlaying, "Display the name of the current song");
    RegConsoleCmd("sm_nowplaying",       Command_NowPlaying, "Display the name of the current song");
    RegConsoleCmd("sm_songname",         Command_NowPlaying, "Display the name of the current song");

    RegConsoleCmd("sm_togglenp",         Command_ToggleNP,   "Toggle music name display in chat");
    RegConsoleCmd("sm_togglenowplaying", Command_ToggleNP,   "Toggle music name display in chat");

    RegConsoleCmd("sm_mn_dump",          Command_DumpMusic,  "Print all song names to console");

    RegAdminCmd("sm_mn_reload", Command_ReloadMusicnames, ADMFLAG_CONFIG, "Reloads music name config");

    HookEvent("round_start", OnRoundStart, EventHookMode_Pre);

    AddAmbientSoundHook(Hook_AmbientSound);

    LoadTranslations("MusicName.phrases");

    g_hCVar_CooldownTime = CreateConVar("sm_musicname_cooldown", "5.0", "Cooldown in seconds before the same song can be announced again", _, true, 1.0);
    g_hCVar_Message      = CreateConVar("sm_musicname_message",  "1",   "Whether to display config message at round start", _, true, 0.0, true, 1.0);
    AutoExecConfig(true);

    g_songNames = new StringMap();
    g_songSegments = new StringMap();
    g_fLastPlayedTime = new StringMap();
    LoadConfig();

    g_cDisplayStyle = new Cookie("display_musicnames", "Display music names cookie", CookieAccess_Private);
    SetCookieMenuItem(CookiesMenu, 0, "Music Names");

    if (!g_bLate)
        return;

    for (int client = 1; client <= MaxClients; client++)
    {
        if (!IsClientInGame(client) || IsFakeClient(client))
            continue;

        if (!AreClientCookiesCached(client))
        {
            g_bDisplay[client] = true;
            continue;
        }

        OnClientCookiesCached(client);
    }
}

//----------------------------------------------------------------------------------------------------
// Purpose: Late load check
//----------------------------------------------------------------------------------------------------
public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max)
{
    g_bLate = late;
    return APLRes_Success;
}

//----------------------------------------------------------------------------------------------------
// Purpose: SourceMod event hooks
//----------------------------------------------------------------------------------------------------
public void OnPluginEnd()
{
    StopSegments();
    ClearSegments();
    delete g_songNames;
    delete g_fLastPlayedTime;
    RemoveAmbientSoundHook(Hook_AmbientSound);
}

public void OnMapStart()
{
    LoadConfig();
}

public void OnMapEnd()
{
    StopSegments();
    ClearSegments();
    delete g_songNames;
    delete g_fLastPlayedTime;
    g_bConfigLoaded = false;
    g_sCurrentSong = "";
}

public void OnClientDisconnected(int client)
{
    g_bDisplay[client] = true;
}

//----------------------------------------------------------------------------------------------------
// Purpose: Cookie functions
//----------------------------------------------------------------------------------------------------
public void OnClientCookiesCached(int client)
{
    char buffer[2];
    g_cDisplayStyle.Get(client, buffer, sizeof(buffer));

    if (buffer[0] == '\0')
        g_cDisplayStyle.Set(client, "1");
    else
        g_bDisplay[client] = view_as<bool>(StringToInt(buffer));
}

public void CookiesMenu(int client, CookieMenuAction actions, any info, char[] buffer, int maxlen)
{
    if (actions == CookieMenuAction_DisplayOption)
        FormatEx(buffer, maxlen, "Display Music Names: %s", g_bDisplay[client] ? "On" : "Off");

    if (actions == CookieMenuAction_SelectOption)
    {
        ToggleFeature(client);
        ShowCookieMenu(client);
    }
}

//----------------------------------------------------------------------------------------------------
// Purpose: Round start event hook
//----------------------------------------------------------------------------------------------------
public void OnRoundStart(Event event, const char[] name, bool dontBroadcast)
{
    g_sCurrentSong = "";
    StopSegments();
    delete g_fLastPlayedTime;
    g_fLastPlayedTime = new StringMap();

    // Print map supported message
    if (g_bConfigLoaded && g_hCVar_Message.BoolValue)
        CreateTimer(5.0, Timer_OnRoundStartPost, _, TIMER_FLAG_NO_MAPCHANGE);
}

public Action Timer_OnRoundStartPost(Handle timer)
{
    CPrintToChatAll("%t %t", "Chat Prefix", "Map Supported");
    return Plugin_Stop;
}

//----------------------------------------------------------------------------------------------------
// Purpose: Now playing command callback
//----------------------------------------------------------------------------------------------------
public Action Command_NowPlaying(int client, int args)
{
    if (!g_bConfigLoaded)
    {
        CPrintToChat(client, "%t %t", "Chat Prefix", "No Config");
        return Plugin_Handled;
    }

    if (g_sCurrentSong[0] == '\0')
    {
        CPrintToChat(client, "%t %t", "Chat Prefix", "No Name");
        return Plugin_Handled;
    }

    CPrintToChat(client, "%t %t", "Chat Prefix", "Now Playing", g_sCurrentSong);
    return Plugin_Handled;
}

//----------------------------------------------------------------------------------------------------
// Purpose: Toggle auto display music command callback
//----------------------------------------------------------------------------------------------------
public Action Command_ToggleNP(int client, int args)
{
    ToggleFeature(client);
    return Plugin_Handled;
}

//----------------------------------------------------------------------------------------------------
// Purpose: Dump music name command callback
//----------------------------------------------------------------------------------------------------
public Action Command_DumpMusic(int client, int args)
{
    if (!EnsureMusicState())
    {
        CReplyToCommand(client, "%t %t", "Chat Prefix", "No Config");
        return Plugin_Handled;
    }

    CReplyToCommand(client, "%t %t", "Chat Prefix", "Check Console for Output");
    PrintToConsole(client, "-------------- Music Names --------------");

    StringMapSnapshot snap = g_songNames.Snapshot();
    int len = snap.Length;
    char szBuffer[256], szSongName[256];

    int count = 0;
    for (int i = 0; i < len; i++)
    {
        snap.GetKey(i, szBuffer, sizeof(szBuffer));
        g_songNames.GetString(szBuffer, szSongName, sizeof(szSongName));
        PrintToConsole(client, "%i. %s", ++count, szSongName);
    }

    delete snap;

    // Timed files: one line per song, with the time it starts at in the file
    snap = g_songSegments.Snapshot();
    len = snap.Length;
    char szTime[16];
    for (int i = 0; i < len; i++)
    {
        snap.GetKey(i, szBuffer, sizeof(szBuffer));

        ArrayList segments;
        g_songSegments.GetValue(szBuffer, segments);

        Segment seg;
        for (int j = 0; j < segments.Length; j++)
        {
            segments.GetArray(j, seg);
            FormatTimestamp(seg.fStart, szTime, sizeof(szTime));
            PrintToConsole(client, "%i. %s (%s at %s)", ++count, seg.sTitle, szBuffer, szTime);
        }
    }

    delete snap;

    PrintToConsole(client, "-----------------------------------------");
    return Plugin_Handled;
}

//----------------------------------------------------------------------------------------------------
// Purpose: Reload config command callback
//----------------------------------------------------------------------------------------------------
public Action Command_ReloadMusicnames(int client, int args)
{
    LoadConfig();

    if (g_bConfigLoaded)
        CPrintToChat(client, "%t %t", "Chat Prefix", "Reload Config");
    else
        CPrintToChat(client, "%t %t", "Chat Prefix", "Reload Failed");

    return Plugin_Handled;
}

//----------------------------------------------------------------------------------------------------
// Purpose: Sound hook callback
//----------------------------------------------------------------------------------------------------
public Action Hook_AmbientSound(char sample[PLATFORM_MAX_PATH], int &entity, float &volume, int &level, int &pitch, float pos[3], int &flags, float &delay)
{
    if (!EnsureMusicState())
        return Plugin_Continue;

    char sFileName[PLATFORM_MAX_PATH];
    GetFileFromPath(sample, sFileName, sizeof(sFileName));
    StringToLowerCase(sFileName);

    // Using "volume 0" to stop music triggers sound hook
    // So check if this is the input
    if (volume == 0.0 || (flags & SND_STOP))
    {
        if (g_aPlayingSegments != null && strcmp(sFileName, g_sPlayingFile) == 0)
            StopSegments();

        return Plugin_Continue;
    }

    ArrayList segments;
    if (g_songSegments.GetValue(sFileName, segments))
    {
        OnTimedSongSound(sFileName, segments, pitch, flags, delay);
        return Plugin_Continue;
    }

    char sBuffer[PLATFORM_MAX_PATH];
    if (g_songNames.GetString(sFileName, sBuffer, sizeof(sBuffer)))
    {
        // Using "volume" input to fade music out also triggers sound hook
        // So check if detected song is same as current song
        if (strcmp(sBuffer, g_sCurrentSong, false) == 0)
            return Plugin_Continue;

        float currentTime = GetGameTime();
        float lastPlayed;

        // Check if the song was played recently
        if (g_fLastPlayedTime.GetValue(sFileName, lastPlayed) && (currentTime - lastPlayed) < g_hCVar_CooldownTime.FloatValue)
            return Plugin_Continue;

        // Update the timestamp
        g_fLastPlayedTime.SetValue(sFileName, currentTime);

        // A new song replaces the timed file, if one was playing
        StopSegments();
        g_sCurrentSong = sBuffer;

        AnnounceCurrentSong();
    }

    return Plugin_Continue;
}

//----------------------------------------------------------------------------------------------------
// Purpose: Sound of a timed file (one music file that chains several songs)
//----------------------------------------------------------------------------------------------------
void OnTimedSongSound(const char[] sFileName, ArrayList segments, int pitch, int flags, float delay)
{
    // ambient_generic sends the file again with these flags for its volume, pitch and fade inputs:
    // only a sound without them, or one spawned with the entity, starts the file from 0:00
    bool bStart = !(flags & (SND_CHANGEVOL | SND_CHANGEPITCH)) || (flags & SND_SPAWNING);

    if (!bStart)
    {
        if ((flags & SND_CHANGEPITCH) && g_aPlayingSegments != null && strcmp(sFileName, g_sPlayingFile) == 0)
            SetPlaybackRate(pitch);

        return;
    }

    float currentTime = GetGameTime();
    float lastPlayed;

    // Restart the clock even when the file was played recently, but do not announce it again
    bool bRecent = g_fLastPlayedTime.GetValue(sFileName, lastPlayed) && (currentTime - lastPlayed) < g_hCVar_CooldownTime.FloatValue;
    g_fLastPlayedTime.SetValue(sFileName, currentTime);

    StopSegments();

    strcopy(g_sPlayingFile, sizeof(g_sPlayingFile), sFileName);
    g_aPlayingSegments = segments;
    g_fAnchorPos = 0.0;
    g_fAnchorTime = currentTime + delay;
    g_fPlaybackRate = PitchToRate(pitch);

    UpdateSegment(!bRecent);
}

//----------------------------------------------------------------------------------------------------
// Purpose: Pitch input on the timed file: the song plays faster or slower from now on
//----------------------------------------------------------------------------------------------------
void SetPlaybackRate(int pitch)
{
    float fRate = PitchToRate(pitch);
    if (fRate == g_fPlaybackRate)
        return;

    float currentTime = GetGameTime();
    g_fAnchorPos = GetPlayingPosition(currentTime);
    g_fAnchorTime = currentTime;
    g_fPlaybackRate = fRate;

    UpdateSegment(true);
}

//----------------------------------------------------------------------------------------------------
// Purpose: Find the song playing in the timed file, announce it if it changed, and wait for the next one
//----------------------------------------------------------------------------------------------------
void UpdateSegment(bool bAnnounce)
{
    delete g_hSegmentTimer;

    float fPos = GetPlayingPosition(GetGameTime());
    int iSegment = FindSegment(g_aPlayingSegments, fPos);

    if (iSegment != g_iPlayingSegment)
    {
        g_iPlayingSegment = iSegment;

        if (iSegment == -1)
        {
            g_sCurrentSong = "";
        }
        else
        {
            Segment seg;
            g_aPlayingSegments.GetArray(iSegment, seg);
            strcopy(g_sCurrentSong, sizeof(g_sCurrentSong), seg.sTitle);

            if (bAnnounce)
                AnnounceCurrentSong();
        }
    }

    if (iSegment + 1 >= g_aPlayingSegments.Length)
        return;

    Segment next;
    g_aPlayingSegments.GetArray(iSegment + 1, next);

    float fWait = (next.fStart - fPos) / g_fPlaybackRate;
    if (fWait < SEGMENT_MIN_WAIT)
        fWait = SEGMENT_MIN_WAIT;

    g_hSegmentTimer = CreateTimer(fWait, Timer_NextSegment);
}

public Action Timer_NextSegment(Handle timer)
{
    // The handle is freed when this callback returns: never delete it here
    g_hSegmentTimer = null;

    if (g_aPlayingSegments != null)
        UpdateSegment(true);

    return Plugin_Stop;
}

//----------------------------------------------------------------------------------------------------
// Purpose: Stop following the timed file
//----------------------------------------------------------------------------------------------------
void StopSegments()
{
    delete g_hSegmentTimer;
    g_aPlayingSegments = null;
    g_sPlayingFile[0] = '\0';
    g_iPlayingSegment = -1;
}

//----------------------------------------------------------------------------------------------------
// Purpose: Free the timed files of the config
//----------------------------------------------------------------------------------------------------
void ClearSegments()
{
    if (g_songSegments == null)
        return;

    StringMapSnapshot snap = g_songSegments.Snapshot();
    char sKey[PLATFORM_MAX_PATH];

    for (int i = 0; i < snap.Length; i++)
    {
        snap.GetKey(i, sKey, sizeof(sKey));

        ArrayList segments;
        g_songSegments.GetValue(sKey, segments);
        delete segments;
    }

    delete snap;
    delete g_songSegments;
}

//----------------------------------------------------------------------------------------------------
// Purpose: Announce the current song to players
//----------------------------------------------------------------------------------------------------
void AnnounceCurrentSong()
{
    if (g_sCurrentSong[0] == '\0')
        return;

    for (int client = 1; client <= MaxClients; client++)
    {
        if (!IsClientInGame(client) || IsFakeClient(client) || !g_bDisplay[client])
            continue;

        CPrintToChat(client, "%t %t", "Chat Prefix", "Now Playing", g_sCurrentSong);
    }
}

//----------------------------------------------------------------------------------------------------
// Purpose: Loads song config
//----------------------------------------------------------------------------------------------------
stock void LoadConfig()
{
    g_bConfigLoaded = false;

    StopSegments();
    ClearSegments();
    delete g_fLastPlayedTime;
    delete g_songNames;
    g_fLastPlayedTime = new StringMap();
    g_songNames = new StringMap();
    g_songSegments = new StringMap();

    char g_sCurrentMap[PLATFORM_MAX_PATH];
    GetCurrentMap(g_sCurrentMap, sizeof(g_sCurrentMap));
    StringToLowerCase(g_sCurrentMap);

    char g_sConfigPath[PLATFORM_MAX_PATH];
    BuildPath(Path_SM, g_sConfigPath, sizeof(g_sConfigPath), "configs/musicname/%s.cfg", g_sCurrentMap);

    KeyValues kv = new KeyValues("music");
    if (!kv.ImportFromFile(g_sConfigPath))
    {
        delete kv;
        return;
    }

    if (!kv.GotoFirstSubKey(false))
    {
        delete kv;
        LogError("[MusicNames] Invalid config formatting for %s", g_sCurrentMap);
        return;
    }

    do
    {
        char sKey[128];
        char sValue[128];

        kv.GetSectionName(sKey, sizeof(sKey));

        // A section instead of a title: one file that chains several songs, keyed by start time
        if (kv.GotoFirstSubKey(false))
        {
            ArrayList segments = LoadSegments(kv, sKey, g_sCurrentMap);
            kv.GoBack();

            if (segments != null)
            {
                ArrayList oldSegments;
                if (g_songSegments.GetValue(sKey, oldSegments))
                    delete oldSegments;

                g_songSegments.SetValue(sKey, segments);
                g_songNames.Remove(sKey);
            }

            continue;
        }

        kv.GetString(NULL_STRING, sValue, sizeof(sValue));
        g_songNames.SetString(sKey, sValue);
    }
    while (kv.GotoNextKey(false));

    delete kv;
    g_bConfigLoaded = true;

    return;
}

//----------------------------------------------------------------------------------------------------
// Purpose: Get file name from file path
//----------------------------------------------------------------------------------------------------
stock void GetFileFromPath(const char[] path, char[] buffer, int maxlen)
{
    char normalizedPath[PLATFORM_MAX_PATH];
    strcopy(normalizedPath, sizeof(normalizedPath), path);
    ReplaceString(normalizedPath, sizeof(normalizedPath), "\\", "/");

    int lastSlash = FindCharInString(normalizedPath, '/', true);
    if (lastSlash != -1)
        strcopy(buffer, maxlen, normalizedPath[lastSlash+1]);
    else
        strcopy(buffer, maxlen, normalizedPath);
}

//----------------------------------------------------------------------------------------------------
// Purpose: Convert string to lowercase
//----------------------------------------------------------------------------------------------------
stock void StringToLowerCase(char[] input)
{
    int i = 0, x;
    while ((x = input[i]) != '\0')
    {
        if ('A' <= x <= 'Z')
            input[i] += ('a' - 'A');
        i++;
    }
}

//----------------------------------------------------------------------------------------------------
// Purpose: Ensure runtime state is valid and config is loaded
//----------------------------------------------------------------------------------------------------
stock bool EnsureMusicState()
{
    if (g_songNames == null)
        g_songNames = new StringMap();

    if (g_songSegments == null)
        g_songSegments = new StringMap();

    if (g_fLastPlayedTime == null)
        g_fLastPlayedTime = new StringMap();

    if (g_bConfigLoaded)
        return true;

    LoadConfig();
    return g_bConfigLoaded;
}

//----------------------------------------------------------------------------------------------------
// Purpose: Toggle feature
//----------------------------------------------------------------------------------------------------
stock void ToggleFeature(int client)
{
    g_bDisplay[client] = !g_bDisplay[client];
    g_cDisplayStyle.Set(client, g_bDisplay[client] ? "1" : "0");

    if (g_bDisplay[client])
        CPrintToChat(client, "%t %t", "Chat Prefix", "Display Status", "Enabled");
    else
        CPrintToChat(client, "%t %t", "Chat Prefix", "Display Status", "Disabled");
}

//----------------------------------------------------------------------------------------------------
// Purpose: Read the songs of a timed file; the KeyValues cursor is on its first song
//----------------------------------------------------------------------------------------------------
stock ArrayList LoadSegments(KeyValues kv, const char[] sFileName, const char[] sMap)
{
    ArrayList segments = new ArrayList(sizeof(Segment));

    do
    {
        char sTime[32];
        kv.GetSectionName(sTime, sizeof(sTime));

        Segment seg;
        if (!ParseTimestamp(sTime, seg.fStart))
        {
            LogError("[MusicNames] Invalid start time \"%s\" for %s in %s (use m:ss, h:mm:ss or seconds)", sTime, sFileName, sMap);
            continue;
        }

        kv.GetString(NULL_STRING, seg.sTitle, sizeof(seg.sTitle));
        segments.PushArray(seg);
    }
    while (kv.GotoNextKey(false));

    if (segments.Length == 0)
    {
        LogError("[MusicNames] No valid song for %s in %s", sFileName, sMap);
        delete segments;
        return null;
    }

    segments.SortCustom(Sort_SegmentsByStart);
    return segments;
}

public int Sort_SegmentsByStart(int index1, int index2, Handle array, Handle hndl)
{
    ArrayList segments = view_as<ArrayList>(array);

    Segment seg1, seg2;
    segments.GetArray(index1, seg1);
    segments.GetArray(index2, seg2);

    if (seg1.fStart < seg2.fStart)
        return -1;

    return seg1.fStart > seg2.fStart ? 1 : 0;
}

//----------------------------------------------------------------------------------------------------
// Purpose: Index of the song playing at a position of the timed file, -1 before the first one
//----------------------------------------------------------------------------------------------------
stock int FindSegment(ArrayList segments, float fPos)
{
    int iSegment = -1;
    Segment seg;

    for (int i = 0; i < segments.Length; i++)
    {
        segments.GetArray(i, seg);
        if (seg.fStart > fPos + SEGMENT_EPSILON)
            break;

        iSegment = i;
    }

    return iSegment;
}

//----------------------------------------------------------------------------------------------------
// Purpose: Position in the timed file, in seconds
//----------------------------------------------------------------------------------------------------
stock float GetPlayingPosition(float fTime)
{
    return g_fAnchorPos + (fTime - g_fAnchorTime) * g_fPlaybackRate;
}

//----------------------------------------------------------------------------------------------------
// Purpose: Playback speed of a pitch (100 = normal speed)
//----------------------------------------------------------------------------------------------------
stock float PitchToRate(int pitch)
{
    return pitch > 0 ? float(pitch) / 100.0 : 1.0;
}

//----------------------------------------------------------------------------------------------------
// Purpose: Parse "m:ss", "h:mm:ss" or plain seconds, the last part may have decimals ("1:47.5")
//----------------------------------------------------------------------------------------------------
stock bool ParseTimestamp(const char[] sTime, float &fSeconds)
{
    int iColons = 0;
    for (int i = 0; sTime[i] != '\0'; i++)
    {
        if (sTime[i] == ':')
            iColons++;
    }

    if (iColons > 2)
        return false;

    char sParts[3][16];
    int iParts = ExplodeString(sTime, ":", sParts, sizeof(sParts), sizeof(sParts[]));

    fSeconds = 0.0;
    for (int i = 0; i < iParts; i++)
    {
        TrimString(sParts[i]);
        if (!IsTimePart(sParts[i], i == iParts - 1))
            return false;

        float fValue = StringToFloat(sParts[i]);

        // Minutes and seconds after a colon stay under 60
        if (i > 0 && fValue >= 60.0)
            return false;

        fSeconds = fSeconds * 60.0 + fValue;
    }

    return true;
}

stock bool IsTimePart(const char[] sPart, bool bAllowDecimals)
{
    int iDigits = 0, iDots = 0;

    for (int i = 0; sPart[i] != '\0'; i++)
    {
        if (IsCharNumeric(sPart[i]))
            iDigits++;
        else if (sPart[i] == '.' && bAllowDecimals)
            iDots++;
        else
            return false;
    }

    return iDigits > 0 && iDots <= 1;
}

//----------------------------------------------------------------------------------------------------
// Purpose: Format seconds as "m:ss"
//----------------------------------------------------------------------------------------------------
stock void FormatTimestamp(float fSeconds, char[] buffer, int maxlen)
{
    int iSeconds = RoundToFloor(fSeconds);
    FormatEx(buffer, maxlen, "%d:%02d", iSeconds / 60, iSeconds % 60);
}
