module rulesd.sync;

import std.algorithm.searching : canFind, startsWith;
import std.array : split;
import std.conv : to;
import std.datetime.systime : Clock;
import std.file : dirEntries, exists, isDir, mkdirRecurse, SpanMode, write;
import std.json;
import std.path : baseName, buildPath, dirName;
import std.process : Config, environment, execute, thisProcessID;
import std.stdio : stderr;
import std.string : strip, splitLines;

import rulesd.config : RulesConfig;

struct RepoSyncStatus
{
    string name;
    string path;
    string branch;
    string head;
    int ahead;
    int behind;
    bool dirty;
    string state = "unknown"; // "in-sync" | "ahead" | "behind" | "dirty" | "pushing" | "error"
    string lastPushAt;
    string lastError;
}

__gshared RepoSyncStatus[] gSyncStatuses;

string stateFilePath()
{
    auto overrideDir = environment.get("RULES_MANAGER_STATE_DIR", "");
    if (overrideDir.length)
        return buildPath(overrideDir, "state.kdl");
    version (Windows)
    {
        auto local = environment.get("LOCALAPPDATA", "");
        if (local.length)
            return buildPath(local, "DevCentr", "RulesManager", "state.kdl");
    }
    auto xdg = environment.get("XDG_STATE_HOME", "");
    if (xdg.length)
        return buildPath(xdg, "devcentr", "rules-manager", "state.kdl");
    auto home = environment.get("HOME", environment.get("USERPROFILE", "."));
    return buildPath(home, ".local", "state", "devcentr", "rules-manager", "state.kdl");
}

string[] discoverRulesRepos(RulesConfig cfg)
{
    string[] repos;
    void addIfRepo(string p)
    {
        if (!p.length || !exists(buildPath(p, ".git")))
            return;
        foreach (existing; repos)
            if (existing == p)
                return;
        repos ~= p;
    }

    addIfRepo(cfg.rulesRepoPath);
    foreach (p; cfg.syncRepos)
        addIfRepo(p);

    // Also discover owned <codeRoot>/github.com/<owner>/agent-rules checkouts
    if (cfg.codeRoot.length)
    {
        auto ghRoot = buildPath(cfg.codeRoot, "github.com");
        if (exists(ghRoot) && isDir(ghRoot))
        {
            try
            {
                foreach (entry; dirEntries(ghRoot, SpanMode.shallow))
                {
                    if (!entry.isDir)
                        continue;
                    auto owner = baseName(entry.name);
                    if (owner.startsWith("."))
                        continue;
                    addIfRepo(buildPath(entry.name, "agent-rules"));
                }
            }
            catch (Exception)
            {
            }
        }
    }
    return repos;
}

private string runGit(string repo, string[] args, out int status)
{
    try
    {
        auto r = execute(["git", "-C", repo] ~ args, null, Config.suppressConsole);
        status = r.status;
        return r.output.strip;
    }
    catch (Exception e)
    {
        status = -1;
        return e.msg;
    }
}

RepoSyncStatus checkAndSyncRepo(string repoPath, bool autoPush)
{
    RepoSyncStatus st;
    st.path = repoPath;
    auto owner = baseName(dirName(repoPath));
    st.name = owner.length ? (owner ~ "/" ~ baseName(repoPath)) : baseName(repoPath);

    int rc;
    st.branch = runGit(repoPath, ["rev-parse", "--abbrev-ref", "HEAD"], rc);
    st.head = runGit(repoPath, ["rev-parse", "--short", "HEAD"], rc);

    auto porcelain = runGit(repoPath, ["status", "--porcelain"], rc);
    st.dirty = porcelain.length > 0;

    auto ab = runGit(repoPath, ["rev-list", "--left-right", "--count", "@{u}...HEAD"], rc);
    if (rc == 0 && ab.length)
    {
        auto parts = ab.split();
        if (parts.length >= 2)
        {
            try
            {
                st.behind = parts[0].to!int;
                st.ahead = parts[1].to!int;
            }
            catch (Exception)
            {
            }
        }
    }

    // Only auto-push when working tree is clean and no git lock exists
    // so we never collide with serialized agent edits/commits.
    bool locked = exists(buildPath(repoPath, ".git", "index.lock"));
    if (autoPush && st.ahead > 0 && !st.dirty && !locked)
    {
        st.state = "pushing";
        auto outPush = runGit(repoPath, ["push"], rc);
        if (rc == 0)
        {
            st.ahead = 0;
            st.lastPushAt = Clock.currTime.toISOExtString();
            st.lastError = "";
        }
        else
        {
            st.lastError = outPush;
            st.state = "error";
            return st;
        }
    }

    if (st.dirty)
        st.state = "dirty";
    else if (st.ahead > 0)
        st.state = "ahead";
    else if (st.behind > 0)
        st.state = "behind";
    else
        st.state = "in-sync";
    return st;
}

RepoSyncStatus[] syncAllRepos(RulesConfig cfg)
{
    auto paths = discoverRulesRepos(cfg);
    RepoSyncStatus[] results;
    foreach (p; paths)
    {
        auto prevPushAt = "";
        foreach (old; gSyncStatuses)
            if (old.path == p && old.lastPushAt.length)
                prevPushAt = old.lastPushAt;
        auto st = checkAndSyncRepo(p, cfg.autoPush);
        if (!st.lastPushAt.length && prevPushAt.length)
            st.lastPushAt = prevPushAt;
        results ~= st;
    }
    gSyncStatuses = results;
    writeStateFile(cfg, results);
    return results;
}

private string kdlEsc(string s)
{
    import std.array : replace;
    return s.replace("\\", "\\\\").replace("\"", "\\\"");
}

void writeStateFile(RulesConfig cfg, const RepoSyncStatus[] statuses)
{
    try
    {
        auto p = stateFilePath();
        mkdirRecurse(dirName(p));
        string buf = "// Written by rulesd (dev-centr/rules-manager). Agents read this to detect rules-manager presence.\n";
        buf ~= "rules-manager pid=" ~ thisProcessID.to!string
            ~ " ipc-port=" ~ cfg.ipcPort.to!string
            ~ " auto-push=" ~ (cfg.autoPush ? "true" : "false")
            ~ " updated-at=\"" ~ Clock.currTime.toISOExtString() ~ "\" {\n";
        foreach (st; statuses)
        {
            buf ~= "    repo \"" ~ kdlEsc(st.name) ~ "\""
                ~ " path=\"" ~ kdlEsc(st.path) ~ "\""
                ~ " branch=\"" ~ kdlEsc(st.branch) ~ "\""
                ~ " head=\"" ~ kdlEsc(st.head) ~ "\""
                ~ " ahead=" ~ st.ahead.to!string
                ~ " behind=" ~ st.behind.to!string
                ~ " dirty=" ~ (st.dirty ? "true" : "false")
                ~ " state=\"" ~ kdlEsc(st.state) ~ "\"";
            if (st.lastPushAt.length)
                buf ~= " last-push-at=\"" ~ kdlEsc(st.lastPushAt) ~ "\"";
            if (st.lastError.length)
                buf ~= " last-error=\"" ~ kdlEsc(st.lastError) ~ "\"";
            buf ~= "\n";
        }
        buf ~= "}\n";
        write(p, buf);
    }
    catch (Exception e)
    {
        stderr.writeln("writeStateFile: ", e.msg);
    }
}

JSONValue syncStatusesToJson(const RepoSyncStatus[] statuses)
{
    JSONValue[] arr;
    foreach (st; statuses)
    {
        arr ~= JSONValue([
            "name": JSONValue(st.name),
            "path": JSONValue(st.path),
            "branch": JSONValue(st.branch),
            "head": JSONValue(st.head),
            "ahead": JSONValue(st.ahead),
            "behind": JSONValue(st.behind),
            "dirty": JSONValue(st.dirty),
            "state": JSONValue(st.state),
            "last_push_at": JSONValue(st.lastPushAt),
            "last_error": JSONValue(st.lastError),
        ]);
    }
    return JSONValue(arr);
}
