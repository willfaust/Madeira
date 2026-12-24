/*
 * Xbox Game runtime Library
 *  GDK Component: XGameSave (local file-backed provider)
 *
 * This library is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 2.1 of the License, or (at your option) any later version.
 *
 * This library is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with this library; if not, write to the Free Software
 * Foundation, Inc., 51 Franklin St, Fifth Floor, Boston, MA 02110-1301, USA
 */

#include "../private.h"
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <map>
#include <mutex>
#include <set>
#include <string>
#include <vector>

#ifndef E_GS_INVALID_CONTAINER_NAME
#define E_GS_INVALID_CONTAINER_NAME    _HRESULT_TYPEDEF_(0x80830001L)
#endif
#ifndef E_GS_OUT_OF_LOCAL_STORAGE
#define E_GS_OUT_OF_LOCAL_STORAGE      _HRESULT_TYPEDEF_(0x80830003L)
#endif
// (xbox-saves-safe) This was 0x80830006, which is E_GS_QUOTA_EXCEEDED in Microsoft's list.
#ifndef E_GS_CONTAINER_NOT_IN_SYNC
#define E_GS_CONTAINER_NOT_IN_SYNC     _HRESULT_TYPEDEF_(0x8083000AL)
#endif
#ifndef E_GS_PROVIDED_BUFFER_TOO_SMALL
#define E_GS_PROVIDED_BUFFER_TOO_SMALL _HRESULT_TYPEDEF_(0x80830007L)
#endif
#ifndef E_GS_BLOB_NOT_FOUND
#define E_GS_BLOB_NOT_FOUND            _HRESULT_TYPEDEF_(0x80830008L)
#endif

namespace fs = std::filesystem;

struct XGameSaveProvider
{
    fs::path rootDir;
    std::string scid;
};

struct XGameSaveContainer
{
    fs::path dir;
    std::string name;
    std::string scid;
    fs::path rootDir;
};

struct XGameSaveUpdate
{
    XGameSaveContainer *container = nullptr;
    struct PendingWrite
    {
        std::string blob;
        std::vector<UINT8> data;
    };
    std::vector<PendingWrite> writes;
    std::vector<std::string> deletes;
};

static std::string Base64Encode( const UINT8 *data, size_t len )
{
    static const char tbl[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    std::string out;
    out.reserve( ((len + 2) / 3) * 4 );
    for (size_t i = 0; i < len; i += 3)
    {
        uint32_t b = static_cast<uint32_t>(data[i]) << 16;
        if (i + 1 < len) b |= static_cast<uint32_t>(data[i + 1]) << 8;
        if (i + 2 < len) b |= static_cast<uint32_t>(data[i + 2]);
        out.push_back( tbl[(b >> 18) & 0x3F] );
        out.push_back( tbl[(b >> 12) & 0x3F] );
        out.push_back( (i + 1 < len) ? tbl[(b >> 6) & 0x3F] : '=' );
        out.push_back( (i + 2 < len) ? tbl[b & 0x3F] : '=' );
    }
    return out;
}

static bool Base64Decode( const std::string &in, std::vector<UINT8> &out )
{
    static const int dec[256] = {
        -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
        -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
        -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,62,-1,-1,-1,63,
        52,53,54,55,56,57,58,59,60,61,-1,-1,-1,-1,-1,-1,
        -1, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9,10,11,12,13,14,
        15,16,17,18,19,20,21,22,23,24,25,-1,-1,-1,-1,-1,
        -1,26,27,28,29,30,31,32,33,34,35,36,37,38,39,40,
        41,42,43,44,45,46,47,48,49,50,51,-1,-1,-1,-1,-1,
        -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
        -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
        -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
        -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
        -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
        -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
        -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
        -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1
    };
    out.clear();
    uint32_t val = 0;
    int valb = -8;
    for (unsigned char c : in)
    {
        if (c == '=') break;
        int d = dec[c];
        if (d == -1) continue;
        val = (val << 6) + d;
        valb += 6;
        if (valb >= 0)
        {
            out.push_back( static_cast<UINT8>((val >> valb) & 0xFF) );
            valb -= 8;
        }
    }
    return true;
}

static bool IsSafeRelPath( const std::string &rel )
{
    if (rel.empty() || rel[0] == '/' || rel[0] == '\\') return false;
    if (rel.find( ".." ) != std::string::npos) return false;
    if (rel.find( ':' ) != std::string::npos) return false;
    return true;
}

static int64_t FileMtimeUnixSecs( const fs::path &p )
{
    std::error_code ec;
    auto ftime = fs::last_write_time( p, ec );
    if (ec) return 0;
    auto sctp = std::chrono::time_point_cast<std::chrono::system_clock::duration>(
        ftime - fs::file_time_type::clock::now() + std::chrono::system_clock::now() );
    return std::chrono::duration_cast<std::chrono::seconds>( sctp.time_since_epoch() ).count();
}

// Saves go up to Xbox only after every cloud save came down in this session:
// otherwise a fresh local save would replace the one from the player's PC.
static std::mutex g_syncedMutex;
static std::set<std::string> g_syncedScids;

// (xbox-saves) env.MADEIRA_XBOX_CLOUD_SAVES = 0: saves stay on this device, nothing goes down or up.
static bool CloudSavesOn()
{
    char buf[8] = {};
    return !(GetEnvironmentVariableA( "MADEIRA_XBOX_CLOUD_SAVES", buf, sizeof( buf ) ) == 1 && buf[0] == '0');
}

// (xbox-saves-safe) A save is written whole or not at all, a container comes down from Xbox whole, a save
// deleted here stays deleted, and each Xbox account has its own saves. Off: env.MADEIRA_XBOX_SAVES_SAFE = 0.
static bool SavesSafe()
{
    char buf[8] = {};
    return !(GetEnvironmentVariableA( "MADEIRA_XBOX_SAVES_SAFE", buf, sizeof( buf ) ) == 1 && buf[0] == '0');
}

// Half a second into the second, so that reading it back in whole seconds gives the same one.
static void SetMtimeUnixSecs( const fs::path &p, int64_t secs )
{
    auto fromNow = std::chrono::seconds( secs ) + std::chrono::milliseconds( 500 ) -
        std::chrono::system_clock::now().time_since_epoch();
    std::error_code ec;
    fs::last_write_time( p, fs::file_time_type::clock::now() +
        std::chrono::duration_cast<fs::file_time_type::duration>( fromNow ), ec );
}

// The time of the newest file in a container; 0 without files.
static int64_t NewestFileSecs( const fs::path &dir )
{
    int64_t newest = 0;
    std::error_code ec;
    for (auto &entry : fs::directory_iterator( dir, ec ))
    {
        int64_t fileTs = entry.is_regular_file( ec ) ? FileMtimeUnixSecs( entry.path() ) : 0;
        if (fileTs > newest) newest = fileTs;
    }
    return newest;
}

static bool WriteWholeFile( const fs::path &p, const void *data, size_t size )
{
    std::ofstream out( p, std::ios::binary | std::ios::trunc );
    if (out && size) out.write( static_cast<const char *>(data), static_cast<std::streamsize>(size) );
    out.close();
    return static_cast<bool>(out);
}

// A new folder for files that are not complete yet, where no game looks.
static fs::path StagingDir( const fs::path &rootDir )
{
    static std::atomic<unsigned> next{ 0 };
    fs::path dir = rootDir / ".madeira_backup" / (".new-" + std::to_string( ++next ));
    std::error_code ec;
    fs::remove_all( dir, ec );
    fs::create_directories( dir, ec );
    return dir;
}

// What the player deleted here, and when: "<seconds> <container>/<blob>", or "<container>/" for all of it.
// Xbox still has it, so without this list the next start would bring it back.
static std::mutex g_deletedMutex;

static std::map<std::string, int64_t> ReadDeleted( const fs::path &rootDir )
{
    std::map<std::string, int64_t> deleted;
    std::ifstream in( rootDir / ".madeira_deleted" );
    std::string line;
    while (std::getline( in, line ))
    {
        size_t sep = line.find( ' ' );
        if (sep != std::string::npos) deleted[line.substr( sep + 1 )] = std::strtoll( line.c_str(), nullptr, 10 );
    }
    return deleted;
}

static void NoteDeleted( const fs::path &rootDir, const std::vector<std::string> &rels )
{
    if (rels.empty()) return;
    std::lock_guard<std::mutex> lock( g_deletedMutex );
    auto deleted = ReadDeleted( rootDir );
    int64_t now = std::chrono::duration_cast<std::chrono::seconds>(
        std::chrono::system_clock::now().time_since_epoch() ).count();
    for (const auto &rel : rels) deleted[rel] = now;
    std::string text;
    for (const auto &d : deleted) text += std::to_string( d.second ) + " " + d.first + "\n";
    std::error_code ec;
    fs::path part = rootDir / ".madeira_deleted.new";
    if (WriteWholeFile( part, text.data(), text.size() )) fs::rename( part, rootDir / ".madeira_deleted", ec );
}

struct CloudBlob
{
    std::string rel;
    std::string b64Atom;
    int64_t cloudTs;
};

static bool FetchCloudBlob( const std::string &scid, const CloudBlob &blob, std::vector<UINT8> &data )
{
    std::string reply;
    if (!MadeiraQueryXodusIpc( "GSAVE_GET " + scid + " " + blob.b64Atom, reply )) return false;
    Base64Decode( reply, data );
    return true;
}

// Brings one container down. The files of a container belong together, so either Xbox's newer copy replaces
// all of them, or this device's stay. False when something could not be fetched or written: the local save is
// then as it was.
static bool BringContainerDown( const XGameSaveProvider *p, const std::string &container, const std::vector<CloudBlob> &blobs )
{
    fs::path dir = p->rootDir / container;
    int64_t cloudTs = 0;
    for (const auto &b : blobs) if (b.cloudTs > cloudTs) cloudTs = b.cloudTs;
    int64_t localTs = NewestFileSecs( dir );
    bool keepLocal = localTs > 0 && (cloudTs <= 0 || localTs >= cloudTs);

    std::map<std::string, int64_t> deleted;
    {
        std::lock_guard<std::mutex> lock( g_deletedMutex );
        deleted = ReadDeleted( p->rootDir );
    }
    auto deletedSince = [&]( const std::string &rel )
    {
        auto it = deleted.find( rel );
        return it != deleted.end() && it->second >= cloudTs;
    };

    std::error_code ec;
    std::vector<std::pair<fs::path, fs::path>> ready; // staged file, final place
    fs::path staging = StagingDir( p->rootDir );
    bool ok = true;
    for (const auto &b : blobs)
    {
        fs::path localPath = p->rootDir / b.rel;
        if (keepLocal && fs::exists( localPath, ec )) continue;
        if (deletedSince( b.rel ) || deletedSince( container + "/" )) continue;
        std::vector<UINT8> data;
        fs::path part = staging / std::to_string( ready.size() );
        if (!FetchCloudBlob( p->scid, b, data ) || !WriteWholeFile( part, data.data(), data.size() ))
        {
            ok = false;
            break;
        }
        ready.emplace_back( part, localPath );
    }
    // Every local file that is about to be replaced is kept in the backup.
    for (size_t i = 0; ok && i < ready.size(); ++i)
    {
        if (!fs::exists( ready[i].second, ec )) continue;
        fs::path backupPath = p->rootDir / ".madeira_backup" / fs::relative( ready[i].second, p->rootDir, ec );
        fs::create_directories( backupPath.parent_path(), ec );
        fs::copy_file( ready[i].second, backupPath, fs::copy_options::overwrite_existing, ec );
        if (ec) ok = false;
    }
    if (ok)
    {
        TRACE( "cloud save %s: %u file(s) come down (localTs=%lld, cloudTs=%lld)\n", container.c_str(),
               static_cast<unsigned>(ready.size()), static_cast<long long>(localTs), static_cast<long long>(cloudTs) );
        // Until all of them are in place they look old, so a cut in between is repaired at the next start.
        // After that they carry the time Xbox has: progress made on the PC later is newer than that.
        for (auto &f : ready)
        {
            fs::create_directories( f.second.parent_path(), ec );
            if (cloudTs > 0) SetMtimeUnixSecs( f.first, 1 );
            fs::rename( f.first, f.second, ec );
            if (ec) ok = false;
        }
        for (auto &f : ready) if (ok && cloudTs > 0) SetMtimeUnixSecs( f.second, cloudTs );
    }
    fs::remove_all( staging, ec );
    return ok;
}

static bool CloudSavesCameDown( const std::string &scid )
{
    std::lock_guard<std::mutex> lock( g_syncedMutex );
    return g_syncedScids.count( scid ) != 0;
}

static void SyncCloudSavesFromXbox( XGameSaveProvider *p )
{
    if (!p || p->scid.empty() || !MadeiraIsXboxSignedIn() || !CloudSavesOn()) return;
    std::string reply; // what follows "OK " (MadeiraQueryXodusIpc)
    if (!MadeiraQueryXodusIpc( "GSAVE_LIST " + p->scid, reply )) return;

    bool complete = true;
    const bool safe = SavesSafe();
    std::map<std::string, std::vector<CloudBlob>> containers;
    size_t pos = 0;
    while (pos < reply.size())
    {
        while (pos < reply.size() && (reply[pos] == ' ' || reply[pos] == '\t')) ++pos;
        if (pos >= reply.size()) break;
        size_t end = reply.find_first_of( " \t\r\n", pos );
        std::string token = (end == std::string::npos) ? reply.substr( pos ) : reply.substr( pos, end - pos );
        pos = (end == std::string::npos) ? reply.size() : end + 1;
        if (token.empty()) continue;

        size_t sep1 = token.find( '|' );
        size_t sep2 = (sep1 == std::string::npos) ? std::string::npos : token.find( '|', sep1 + 1 );
        if (sep1 == std::string::npos || sep2 == std::string::npos) continue;

        std::string b64Rel = token.substr( 0, sep1 );
        std::string b64Atom = token.substr( sep1 + 1, sep2 - sep1 - 1 );
        int64_t cloudTs = std::strtoll( token.substr( sep2 + 1 ).c_str(), nullptr, 10 );

        std::vector<UINT8> relBytes;
        Base64Decode( b64Rel, relBytes );
        std::string rel( relBytes.begin(), relBytes.end() );
        if (!IsSafeRelPath( rel )) continue;
        if (safe)
        {
            size_t slash = rel.rfind( '/' );
            if (slash != std::string::npos) containers[rel.substr( 0, slash )].push_back( { rel, b64Atom, cloudTs } );
            continue;
        }

        fs::path localPath = p->rootDir / rel;
        std::error_code ec;
        if (fs::exists( localPath, ec ))
        {
            int64_t localTs = FileMtimeUnixSecs( localPath );
            if (cloudTs <= 0 || localTs >= cloudTs)
            {
                TRACE( "cloud save %s: keeping local (localTs=%lld, cloudTs=%lld)\n",
                       rel.c_str(), static_cast<long long>(localTs), static_cast<long long>(cloudTs) );
                continue;
            }
            // Back up existing local save before downloading newer cloud save
            fs::path backupPath = p->rootDir / ".madeira_backup" / rel;
            fs::create_directories( backupPath.parent_path(), ec );
            fs::copy_file( localPath, backupPath, fs::copy_options::overwrite_existing, ec );
            TRACE( "cloud save %s: backed up local to %s before cloud download\n",
                   rel.c_str(), backupPath.string().c_str() );
        }

        std::string blobReply;
        if (!MadeiraQueryXodusIpc( "GSAVE_GET " + p->scid + " " + b64Atom, blobReply ))
        {
            complete = false;
            continue;
        }
        std::vector<UINT8> data;
        Base64Decode( blobReply, data );
        fs::create_directories( localPath.parent_path(), ec );
        std::ofstream out( localPath, std::ios::binary | std::ios::trunc );
        if (out && !data.empty())
            out.write( reinterpret_cast<const char *>(data.data()), static_cast<std::streamsize>(data.size()) );
        out.close();
        if (!out) complete = false;
    }
    for (const auto &c : containers)
    {
        if (!BringContainerDown( p, c.first, c.second )) complete = false;
    }
    if (complete)
    {
        std::lock_guard<std::mutex> lock( g_syncedMutex );
        g_syncedScids.insert( p->scid );
    }
}

static fs::path GetSaveRoot( const char *configurationId )
{
    char appData[MAX_PATH] = {};
    if (!GetEnvironmentVariableA( "LOCALAPPDATA", appData, MAX_PATH ))
    {
        std::strcpy( appData, "C:\\Users\\Public" );
    }
    fs::path p = fs::path( appData ) / "Madeira" / "XboxSaves";
    std::string folder = (configurationId && *configurationId) ? configurationId : "default";
    std::error_code ec;
    // The account that uses these saves first keeps this folder. Another account gets one of its own, so one
    // player's saves never go up into another player's Xbox cloud.
    char xuid[64] = {};
    if (SavesSafe() && MadeiraIsXboxSignedIn() &&
        GetEnvironmentVariableA( "MADEIRA_XBOX_XUID", xuid, sizeof( xuid ) ) > 0 && std::strtoull( xuid, nullptr, 10 ) != 0)
    {
        static std::mutex ownerMutex;
        std::lock_guard<std::mutex> lock( ownerMutex );
        fs::create_directories( p, ec );
        std::string owner;
        {
            std::ifstream in( p / (folder + ".owner") );
            in >> owner;
        }
        if (owner.empty()) WriteWholeFile( p / (folder + ".owner"), xuid, std::strlen( xuid ) );
        else if (owner != xuid) folder += std::string( "." ) + xuid;
    }
    p /= folder;
    fs::create_directories( p, ec );
    return p;
}

// Sends a container's files up to Xbox, one container at a time: two at once could leave the older one on Xbox.
static void UploadContainer( const fs::path &dir, const std::string &name, const std::string &scid )
{
    static std::mutex uploadMutex;
    std::lock_guard<std::mutex> lock( uploadMutex );
    std::error_code ec;
    // The folder's own time too: it is what a deleted file changes.
    int64_t localTs = std::max( NewestFileSecs( dir ), FileMtimeUnixSecs( dir ) );
    std::string cmd = "GSAVE_SYNC_CONTAINER " + scid + " " +
        Base64Encode( reinterpret_cast<const UINT8 *>(name.data()), name.size() ) + " " + std::to_string( localTs );
    for (auto &entry : fs::directory_iterator( dir, ec ))
    {
        if (!entry.is_regular_file( ec )) continue;
        std::string blobName = entry.path().filename().string();
        std::ifstream in( entry.path(), std::ios::binary | std::ios::ate );
        std::streamsize sz = in ? static_cast<std::streamsize>(in.tellg()) : -1;
        if (sz < 0) return; // never a list that lacks a file
        in.seekg( 0, std::ios::beg );
        std::vector<UINT8> buf( static_cast<size_t>(sz) );
        if (sz > 0 && !in.read( reinterpret_cast<char *>(buf.data()), sz )) return;
        cmd += " " + Base64Encode( reinterpret_cast<const UINT8 *>(blobName.data()), blobName.size() ) + "=" +
            Base64Encode( buf.data(), buf.size() );
    }
    std::string reply;
    bool sent = MadeiraQueryXodusIpc( cmd, reply );
    TRACE( "cloud upload %s: %s %s\n", name.c_str(), sent ? "sent" : "not sent", reply.c_str() );
}

class XGameSaveImpl : public IXGameSaveImpl3
{
public:
    HRESULT WINAPI QueryInterface( REFIID iid, void **out ) noexcept override
    {
        if (!out) return E_POINTER;
        *out = nullptr;

        static constexpr GUID IID_IXGameSaveImpl_V4 =
            { 0xab4ae4fb, 0x6508, 0x4950, { 0xa0, 0x32, 0x45, 0xfd, 0x4b, 0xf8, 0xc4, 0x3b } };

        if ( iid == __uuidof( IUnknown ) ||
             iid == __uuidof( IInspectable ) ||
             iid == __uuidof( IAgileObject ) ||
             iid == __uuidof( IXGameSaveImpl ) ||
             iid == __uuidof( IXGameSaveImpl2 ) ||
             iid == __uuidof( IXGameSaveImpl3 ) ||
             IsEqualGUID( iid, IID_IXGameSaveImpl_V4 ) )
        {
            AddRef();
            *out = static_cast<IXGameSaveImpl3 *>(this);
            return S_OK;
        }

        FIXME( "%s not implemented, returning E_NOINTERFACE.\n", debugstr_guid( &iid ) );
        return E_NOINTERFACE;
    }

    ULONG WINAPI AddRef() noexcept override { return static_cast<ULONG>(++ref); }
    ULONG WINAPI Release() noexcept override { return static_cast<ULONG>(--ref); }

    HRESULT WINAPI XGameSaveInitializeProvider( XUserHandle requestingUser, const char *configurationId, BOOLEAN syncOnDemand, XGameSaveProviderHandle *provider ) override
    {
        if (!provider) return E_POINTER;
        auto *p = new XGameSaveProvider();
        p->rootDir = GetSaveRoot( configurationId );
        p->scid = configurationId ? configurationId : "";
        SyncCloudSavesFromXbox( p );
        *provider = p;
        return S_OK;
    }

    HRESULT WINAPI XGameSaveInitializeProviderAsync( XUserHandle requestingUser, const char *configurationId, BOOLEAN syncOnDemand, XAsyncBlock *async ) override
    {
        if (!async) return E_INVALIDARG;
        std::string *cfg = new std::string( configurationId ? configurationId : "default" );
        HRESULT hr = ::XAsyncBegin( async, cfg, reinterpret_cast<const void *>(this), "XGameSaveInit",
            []( XAsyncOp op, const XAsyncProviderData *data ) -> HRESULT
            {
                auto *cfgPtr = static_cast<std::string *>(data->context);
                if (op == XAsyncOp::DoWork)
                {
                    auto *p = new XGameSaveProvider();
                    p->rootDir = GetSaveRoot( cfgPtr->c_str() );
                    if (*cfgPtr != "default") p->scid = *cfgPtr;
                    SyncCloudSavesFromXbox( p );
                    // Stash pointer in cfgPtr? No, allocate and pass via context or create in GetResult;
                    // Instead, keep provider in a tiny wrapper or sync now so GetResult is instant.
                    delete p;
                    ::XAsyncComplete( data->async, S_OK, sizeof( XGameSaveProviderHandle ) );
                }
                else if (op == XAsyncOp::GetResult)
                {
                    if (data->bufferSize < sizeof( XGameSaveProviderHandle )) return E_NOT_SUFFICIENT_BUFFER;
                    auto *p = new XGameSaveProvider();
                    p->rootDir = GetSaveRoot( cfgPtr->c_str() );
                    if (*cfgPtr != "default") p->scid = *cfgPtr;
                    *static_cast<XGameSaveProviderHandle *>(data->buffer) = p;
                }
                else if (op == XAsyncOp::Cleanup)
                {
                    delete cfgPtr;
                }
                return S_OK;
            } );
        if (FAILED( hr ))
        {
            delete cfg;
            return hr;
        }
        return ::XAsyncSchedule( async, 0 );
    }

    HRESULT WINAPI XGameSaveInitializeProviderResult( XAsyncBlock *async, XGameSaveProviderHandle *provider ) override
    {
        if (!provider) return E_POINTER;
        return ::XAsyncGetResult( async, reinterpret_cast<const void *>(this), sizeof( XGameSaveProviderHandle ), provider, nullptr );
    }

    void WINAPI XGameSaveCloseProvider( XGameSaveProviderHandle provider ) override
    {
        delete provider;
    }

    HRESULT WINAPI XGameSaveGetRemainingQuota( XGameSaveProviderHandle provider, INT64 *remainingQuota ) override
    {
        if (!remainingQuota) return E_POINTER;
        *remainingQuota = 256LL * 1024LL * 1024LL;
        return S_OK;
    }

    HRESULT WINAPI XGameSaveGetRemainingQuotaAsync( XGameSaveProviderHandle provider, XAsyncBlock *async ) override
    {
        if (!async) return E_INVALIDARG;
        HRESULT hr = ::XAsyncBegin( async, nullptr, reinterpret_cast<const void *>(this), "XGameSaveQuota",
            []( XAsyncOp op, const XAsyncProviderData *data ) -> HRESULT
            {
                if (op == XAsyncOp::DoWork) ::XAsyncComplete( data->async, S_OK, sizeof( INT64 ) );
                else if (op == XAsyncOp::GetResult)
                {
                    if (data->bufferSize < sizeof( INT64 )) return E_NOT_SUFFICIENT_BUFFER;
                    *static_cast<INT64 *>(data->buffer) = 256LL * 1024LL * 1024LL;
                }
                return S_OK;
            } );
        if (FAILED( hr )) return hr;
        return ::XAsyncSchedule( async, 0 );
    }

    HRESULT WINAPI XGameSaveGetRemainingQuotaResult( XAsyncBlock *async, INT64 *remainingQuota ) override
    {
        if (!remainingQuota) return E_POINTER;
        return ::XAsyncGetResult( async, reinterpret_cast<const void *>(this), sizeof( INT64 ), remainingQuota, nullptr );
    }

    HRESULT WINAPI XGameSaveDeleteContainer( XGameSaveProviderHandle provider, const char *containerName ) override
    {
        if (!provider || !containerName) return E_INVALIDARG;
        std::error_code ec;
        if (SavesSafe())
        {
            // An empty name would be the folder of every save.
            if (!IsSafeRelPath( containerName )) return E_GS_INVALID_CONTAINER_NAME;
            NoteDeleted( provider->rootDir, { std::string( containerName ) + "/" } );
        }
        fs::remove_all( provider->rootDir / containerName, ec );
        return S_OK;
    }

    HRESULT WINAPI XGameSaveDeleteContainerAsync( XGameSaveProviderHandle provider, const char *containerName, XAsyncBlock *async ) override
    {
        HRESULT res = XGameSaveDeleteContainer( provider, containerName );
        if (!async) return E_INVALIDARG;
        HRESULT hr = ::XAsyncBegin( async, reinterpret_cast<void *>(static_cast<INT_PTR>(res)), reinterpret_cast<const void *>(this), "XGameSaveDel",
            []( XAsyncOp op, const XAsyncProviderData *data ) -> HRESULT
            {
                if (op == XAsyncOp::DoWork) ::XAsyncComplete( data->async, static_cast<HRESULT>(reinterpret_cast<INT_PTR>(data->context)), 0 );
                return S_OK;
            } );
        if (FAILED( hr )) return hr;
        return ::XAsyncSchedule( async, 0 );
    }

    HRESULT WINAPI XGameSaveDeleteContainerResult( XAsyncBlock *async ) override
    {
        return ::XAsyncGetStatus( async, FALSE );
    }

    HRESULT WINAPI XGameSaveGetContainerInfo( XGameSaveProviderHandle provider, const char *containerName, void *context, XGameSaveContainerInfoCallback *callback ) override
    {
        if (!provider || !containerName || !callback) return E_INVALIDARG;
        fs::path dir = provider->rootDir / containerName;
        std::error_code ec;
        if (!fs::exists( dir, ec )) return E_GS_CONTAINER_NOT_IN_SYNC;
        XGameSaveContainerInfo info{};
        info.name = containerName;
        info.displayName = containerName;
        for (auto &entry : fs::directory_iterator( dir, ec ))
        {
            if (entry.is_regular_file( ec ))
            {
                ++info.blobCount;
                info.totalSize += entry.file_size( ec );
            }
        }
        info.lastModifiedTime = NewestFileSecs( dir );
        callback( &info, context );
        return S_OK;
    }

    HRESULT WINAPI XGameSaveEnumerateContainerInfo( XGameSaveProviderHandle provider, void *context, XGameSaveContainerInfoCallback *callback ) override
    {
        return XGameSaveEnumerateContainerInfoByName( provider, nullptr, context, callback );
    }

    HRESULT WINAPI XGameSaveEnumerateContainerInfoByName( XGameSaveProviderHandle provider, const char *containerNamePrefix, void *context, XGameSaveContainerInfoCallback *callback ) override
    {
        if (!provider || !callback) return E_INVALIDARG;
        std::error_code ec;
        for (auto &entry : fs::directory_iterator( provider->rootDir, ec ))
        {
            if (!entry.is_directory( ec )) continue;
            std::string name = entry.path().filename().string();
            if (name == ".madeira_backup") continue;
            if (containerNamePrefix && *containerNamePrefix && name.rfind( containerNamePrefix, 0 ) != 0) continue;
            XGameSaveContainerInfo info{};
            info.name = name.c_str();
            info.displayName = name.c_str();
            for (auto &blob : fs::directory_iterator( entry.path(), ec ))
            {
                if (blob.is_regular_file( ec ))
                {
                    ++info.blobCount;
                    info.totalSize += blob.file_size( ec );
                }
            }
            info.lastModifiedTime = NewestFileSecs( entry.path() );
            if (!callback( &info, context )) break;
        }
        return S_OK;
    }

    HRESULT WINAPI XGameSaveCreateContainer( XGameSaveProviderHandle provider, const char *containerName, XGameSaveContainerHandle *containerContext ) override
    {
        if (!provider || !containerName || !containerContext) return E_INVALIDARG;
        auto *c = new XGameSaveContainer();
        c->dir = provider->rootDir / containerName;
        c->name = containerName;
        c->scid = provider->scid;
        c->rootDir = provider->rootDir;
        std::error_code ec;
        fs::create_directories( c->dir, ec );
        *containerContext = c;
        return S_OK;
    }

    void WINAPI XGameSaveCloseContainer( XGameSaveContainerHandle context ) override
    {
        delete context;
    }

    HRESULT WINAPI XGameSaveEnumerateBlobInfo( XGameSaveContainerHandle container, void *context, XGameSaveBlobInfoCallback *callback ) override
    {
        return XGameSaveEnumerateBlobInfoByName( container, nullptr, context, callback );
    }

    HRESULT WINAPI XGameSaveEnumerateBlobInfoByName( XGameSaveContainerHandle container, const char *blobNamePrefix, void *context, XGameSaveBlobInfoCallback *callback ) override
    {
        if (!container || !callback) return E_INVALIDARG;
        std::error_code ec;
        for (auto &entry : fs::directory_iterator( container->dir, ec ))
        {
            if (!entry.is_regular_file( ec )) continue;
            std::string name = entry.path().filename().string();
            if (blobNamePrefix && *blobNamePrefix && name.rfind( blobNamePrefix, 0 ) != 0) continue;
            XGameSaveBlobInfo info{};
            info.name = name.c_str();
            info.size = static_cast<UINT32>(entry.file_size( ec ));
            if (!callback( &info, context )) break;
        }
        return S_OK;
    }

    HRESULT WINAPI XGameSaveReadBlobData( XGameSaveContainerHandle container, const char **blobNames, UINT32 *countOfBlobs, SIZE_T blobsSize, XGameSaveBlob *blobData ) override
    {
        if (!container || !blobNames || !countOfBlobs || !blobData) return E_INVALIDARG;
        UINT32 count = *countOfBlobs;
        UINT8 *cursor = reinterpret_cast<UINT8 *>(blobData + count);
        SIZE_T remaining = (blobsSize > count * sizeof( XGameSaveBlob )) ? (blobsSize - count * sizeof( XGameSaveBlob )) : 0;
        UINT32 readCount = 0;

        for (UINT32 i = 0; i < count; ++i)
        {
            if (!blobNames[i]) continue;
            std::ifstream in( container->dir / blobNames[i], std::ios::binary | std::ios::ate );
            if (!in) return E_GS_BLOB_NOT_FOUND;
            std::streamsize sz = in.tellg();
            in.seekg( 0, std::ios::beg );
            SIZE_T nameLen = std::strlen( blobNames[i] ) + 1;
            if (remaining < nameLen + static_cast<SIZE_T>(sz)) return E_GS_PROVIDED_BUFFER_TOO_SMALL;
            char *nameOut = reinterpret_cast<char *>(cursor);
            std::memcpy( nameOut, blobNames[i], nameLen );
            cursor += nameLen;
            remaining -= nameLen;
            UINT8 *dataOut = cursor;
            if (sz > 0) in.read( reinterpret_cast<char *>(dataOut), sz );
            cursor += sz;
            remaining -= static_cast<SIZE_T>(sz);
            blobData[readCount].info.name = nameOut;
            blobData[readCount].info.size = static_cast<UINT32>(sz);
            blobData[readCount].data = dataOut;
            ++readCount;
        }
        *countOfBlobs = readCount;
        return S_OK;
    }

    struct AsyncReadContext
    {
        XGameSaveContainerHandle container;
        std::vector<std::string> names;
        std::vector<std::vector<UINT8>> payloads;
        HRESULT status = S_OK;
    };

    HRESULT WINAPI XGameSaveReadBlobDataAsync( XGameSaveContainerHandle container, const char **blobNames, UINT32 countOfBlobs, XAsyncBlock *async ) override
    {
        if (!container || !blobNames || !async) return E_INVALIDARG;
        auto *ctx = new AsyncReadContext();
        ctx->container = container;
        for (UINT32 i = 0; i < countOfBlobs; ++i)
        {
            if (blobNames[i]) ctx->names.emplace_back( blobNames[i] );
        }
        HRESULT hr = ::XAsyncBegin( async, ctx, reinterpret_cast<const void *>(this), "XGameSaveRead",
            []( XAsyncOp op, const XAsyncProviderData *data ) -> HRESULT
            {
                auto *c = static_cast<AsyncReadContext *>(data->context);
                if (op == XAsyncOp::DoWork)
                {
                    SIZE_T totalBytes = c->names.size() * sizeof( XGameSaveBlob );
                    for (const auto &n : c->names)
                    {
                        std::ifstream in( c->container->dir / n, std::ios::binary | std::ios::ate );
                        if (!in)
                        {
                            c->status = E_GS_BLOB_NOT_FOUND;
                            ::XAsyncComplete( data->async, E_GS_BLOB_NOT_FOUND, 0 );
                            return S_OK;
                        }
                        std::streamsize sz = in.tellg();
                        in.seekg( 0, std::ios::beg );
                        std::vector<UINT8> buf( static_cast<size_t>(sz > 0 ? sz : 0) );
                        if (sz > 0) in.read( reinterpret_cast<char *>(buf.data()), sz );
                        totalBytes += n.size() + 1 + buf.size();
                        c->payloads.push_back( std::move( buf ) );
                    }
                    ::XAsyncComplete( data->async, S_OK, totalBytes );
                }
                else if (op == XAsyncOp::GetResult)
                {
                    if (FAILED( c->status )) return c->status;
                    UINT32 count = static_cast<UINT32>(c->names.size());
                    auto *blobData = static_cast<XGameSaveBlob *>(data->buffer);
                    UINT8 *cursor = reinterpret_cast<UINT8 *>(blobData + count);
                    SIZE_T remaining = (data->bufferSize > count * sizeof( XGameSaveBlob ))
                        ? (data->bufferSize - count * sizeof( XGameSaveBlob )) : 0;
                    for (UINT32 i = 0; i < count; ++i)
                    {
                        SIZE_T nameLen = c->names[i].size() + 1;
                        SIZE_T dataLen = c->payloads[i].size();
                        if (remaining < nameLen + dataLen) return E_GS_PROVIDED_BUFFER_TOO_SMALL;
                        char *nameOut = reinterpret_cast<char *>(cursor);
                        std::memcpy( nameOut, c->names[i].c_str(), nameLen );
                        cursor += nameLen;
                        remaining -= nameLen;
                        UINT8 *dataOut = cursor;
                        if (dataLen > 0) std::memcpy( dataOut, c->payloads[i].data(), dataLen );
                        cursor += dataLen;
                        remaining -= dataLen;
                        blobData[i].info.name = nameOut;
                        blobData[i].info.size = static_cast<UINT32>(dataLen);
                        blobData[i].data = dataOut;
                    }
                }
                else if (op == XAsyncOp::Cleanup)
                {
                    delete c;
                }
                return S_OK;
            } );
        if (FAILED( hr ))
        {
            delete ctx;
            return hr;
        }
        return ::XAsyncSchedule( async, 0 );
    }

    HRESULT WINAPI XGameSaveReadBlobDataResult( XAsyncBlock *async, SIZE_T blobsSize, XGameSaveBlob *blobData, UINT32 *countOfBlobs ) override
    {
        if (!blobData || !countOfBlobs) return E_INVALIDARG;
        SIZE_T resultSize = 0;
        HRESULT hr = ::XAsyncGetResult( async, reinterpret_cast<const void *>(this), blobsSize, blobData, &resultSize );
        if (FAILED( hr ))
        {
            *countOfBlobs = 0;
            return hr;
        }
        UINT32 count = 0;
        if (resultSize >= sizeof( XGameSaveBlob ))
        {
            // Count populated entries bounded by blobsSize
            SIZE_T maxEntries = blobsSize / sizeof( XGameSaveBlob );
            while (count < maxEntries && blobData[count].info.name != nullptr &&
                   reinterpret_cast<const UINT8 *>(blobData[count].info.name) >= reinterpret_cast<const UINT8 *>(blobData) &&
                   reinterpret_cast<const UINT8 *>(blobData[count].info.name) < reinterpret_cast<const UINT8 *>(blobData) + resultSize)
            {
                ++count;
            }
        }
        *countOfBlobs = count;
        return S_OK;
    }

    HRESULT WINAPI XGameSaveCreateUpdate( XGameSaveContainerHandle container, const char *containerDisplayName, XGameSaveUpdateHandle *updateContext ) override
    {
        if (!container || !updateContext) return E_INVALIDARG;
        auto *u = new XGameSaveUpdate();
        u->container = container;
        *updateContext = u;
        return S_OK;
    }

    void WINAPI XGameSaveCloseUpdate( XGameSaveUpdateHandle context ) override
    {
        delete context;
    }

    HRESULT WINAPI XGameSaveSubmitBlobWrite( XGameSaveUpdateHandle updateContext, const char *blobName, UINT8 *data, SIZE_T byteCount ) override
    {
        if (!updateContext || !blobName) return E_INVALIDARG;
        XGameSaveUpdate::PendingWrite pw;
        pw.blob = blobName;
        if (data && byteCount > 0) pw.data.assign( data, data + byteCount );
        updateContext->writes.push_back( std::move( pw ) );
        return S_OK;
    }

    HRESULT WINAPI XGameSaveSubmitBlobDelete( XGameSaveUpdateHandle updateContext, const char *blobName ) override
    {
        if (!updateContext || !blobName) return E_INVALIDARG;
        updateContext->deletes.emplace_back( blobName );
        return S_OK;
    }

    // Writes an update to this device: every new file is complete before the first one takes its place, so a
    // full disk or an app that iOS ends in the middle leaves the save from before.
    static HRESULT SaveUpdateHere( XGameSaveUpdateHandle updateContext )
    {
        const XGameSaveContainer *c = updateContext->container;
        std::error_code ec;
        fs::create_directories( c->dir, ec );
        fs::path staging = StagingDir( c->rootDir );
        for (size_t i = 0; i < updateContext->writes.size(); ++i)
        {
            const auto &w = updateContext->writes[i];
            if (!WriteWholeFile( staging / std::to_string( i ), w.data.data(), w.data.size() ))
            {
                fs::remove_all( staging, ec );
                return E_GS_OUT_OF_LOCAL_STORAGE;
            }
        }
        std::vector<std::string> gone;
        for (const auto &del : updateContext->deletes)
        {
            fs::remove( c->dir / del, ec );
            gone.push_back( c->name + "/" + del );
        }
        if (!c->scid.empty()) NoteDeleted( c->rootDir, gone );
        HRESULT hr = S_OK;
        for (size_t i = 0; i < updateContext->writes.size(); ++i)
        {
            fs::path place = c->dir / updateContext->writes[i].blob;
            fs::create_directories( place.parent_path(), ec );
            fs::rename( staging / std::to_string( i ), place, ec );
            if (ec) hr = E_FAIL;
        }
        fs::remove_all( staging, ec );
        updateContext->writes.clear();
        updateContext->deletes.clear();
        return hr;
    }

    HRESULT WINAPI XGameSaveSubmitUpdate( XGameSaveUpdateHandle updateContext ) override
    {
        if (!updateContext || !updateContext->container) return E_INVALIDARG;
        if (SavesSafe())
        {
            HRESULT hr = SaveUpdateHere( updateContext );
            const XGameSaveContainer *c = updateContext->container;
            if (SUCCEEDED( hr ) && !c->scid.empty() && MadeiraIsXboxSignedIn() && CloudSavesCameDown( c->scid ))
                UploadContainer( c->dir, c->name, c->scid );
            return hr;
        }
        std::error_code ec;
        fs::create_directories( updateContext->container->dir, ec );
        for (const auto &del : updateContext->deletes)
        {
            fs::remove( updateContext->container->dir / del, ec );
        }
        for (const auto &w : updateContext->writes)
        {
            std::ofstream out( updateContext->container->dir / w.blob, std::ios::binary | std::ios::trunc );
            if (out && !w.data.empty())
                out.write( reinterpret_cast<const char *>(w.data.data()), static_cast<std::streamsize>(w.data.size()) );
        }
        updateContext->writes.clear();
        updateContext->deletes.clear();

        if (!updateContext->container->scid.empty() && MadeiraIsXboxSignedIn() && CloudSavesCameDown( updateContext->container->scid ))
        {
            std::string b64Container = Base64Encode(
                reinterpret_cast<const UINT8 *>(updateContext->container->name.data()),
                updateContext->container->name.size() );
            // Writing into an existing file does not change its folder's time: take the newest file's.
            int64_t localTs = FileMtimeUnixSecs( updateContext->container->dir );
            for (auto &entry : fs::directory_iterator( updateContext->container->dir, ec ))
            {
                int64_t fileTs = entry.is_regular_file( ec ) ? FileMtimeUnixSecs( entry.path() ) : 0;
                if (fileTs > localTs) localTs = fileTs;
            }
            std::string cmd = "GSAVE_SYNC_CONTAINER " + updateContext->container->scid + " " +
                b64Container + " " + std::to_string( localTs );
            for (auto &entry : fs::directory_iterator( updateContext->container->dir, ec ))
            {
                if (!entry.is_regular_file( ec )) continue;
                std::string blobName = entry.path().filename().string();
                std::ifstream in( entry.path(), std::ios::binary | std::ios::ate );
                if (!in) continue;
                std::streamsize sz = in.tellg();
                in.seekg( 0, std::ios::beg );
                std::vector<UINT8> buf( static_cast<size_t>(sz > 0 ? sz : 0) );
                if (sz > 0) in.read( reinterpret_cast<char *>(buf.data()), sz );
                std::string b64Name = Base64Encode( reinterpret_cast<const UINT8 *>(blobName.data()), blobName.size() );
                std::string b64Data = buf.empty() ? std::string() : Base64Encode( buf.data(), buf.size() );
                cmd += " " + b64Name + "=" + b64Data;
            }
            std::string reply;
            MadeiraQueryXodusIpc( cmd, reply );
            TRACE( "cloud upload %s: %s\n", updateContext->container->name.c_str(), reply.c_str() );
        }
        return S_OK;
    }

    struct AsyncSubmitContext
    {
        HRESULT status;
        bool upload;
        fs::path dir;
        std::string name;
        std::string scid;
    };

    HRESULT WINAPI XGameSaveSubmitUpdateAsync( XGameSaveUpdateHandle updateContext, XAsyncBlock *async ) override
    {
        if (SavesSafe())
        {
            if (!async || !updateContext || !updateContext->container) return E_INVALIDARG;
            // The game's thread only writes the files. Sending them to Xbox takes seconds (minutes on a bad
            // connection) and runs on the queue, as the game asked; it needs nothing of the update's handles.
            const XGameSaveContainer *c = updateContext->container;
            auto *ctx = new AsyncSubmitContext();
            ctx->status = SaveUpdateHere( updateContext );
            ctx->upload = SUCCEEDED( ctx->status ) && !c->scid.empty() && MadeiraIsXboxSignedIn() && CloudSavesCameDown( c->scid );
            ctx->dir = c->dir;
            ctx->name = c->name;
            ctx->scid = c->scid;
            HRESULT beginHr = ::XAsyncBegin( async, ctx, reinterpret_cast<const void *>(this), "XGameSaveSubmit",
                []( XAsyncOp op, const XAsyncProviderData *data ) -> HRESULT
                {
                    auto *c = static_cast<AsyncSubmitContext *>(data->context);
                    if (op == XAsyncOp::DoWork)
                    {
                        if (c->upload) UploadContainer( c->dir, c->name, c->scid );
                        ::XAsyncComplete( data->async, c->status, 0 );
                    }
                    else if (op == XAsyncOp::Cleanup)
                    {
                        delete c;
                    }
                    return S_OK;
                } );
            if (FAILED( beginHr ))
            {
                delete ctx;
                return beginHr;
            }
            return ::XAsyncSchedule( async, 0 );
        }
        HRESULT res = XGameSaveSubmitUpdate( updateContext );
        if (!async) return E_INVALIDARG;
        HRESULT hr = ::XAsyncBegin( async, reinterpret_cast<void *>(static_cast<INT_PTR>(res)), reinterpret_cast<const void *>(this), "XGameSaveSubmit",
            []( XAsyncOp op, const XAsyncProviderData *data ) -> HRESULT
            {
                if (op == XAsyncOp::DoWork) ::XAsyncComplete( data->async, static_cast<HRESULT>(reinterpret_cast<INT_PTR>(data->context)), 0 );
                return S_OK;
            } );
        if (FAILED( hr )) return hr;
        return ::XAsyncSchedule( async, 0 );
    }

    HRESULT WINAPI XGameSaveSubmitUpdateResult( XAsyncBlock *async ) override
    {
        return ::XAsyncGetStatus( async, FALSE );
    }

    HRESULT WINAPI XGameSaveFilesGetFolderWithUiAsync( XUserHandle requestingUser, const char *configurationId, XAsyncBlock *async ) override
    {
        if (!async) return E_INVALIDARG;
        std::string *pathStr = new std::string( GetSaveRoot( configurationId ).string() );
        HRESULT hr = ::XAsyncBegin( async, pathStr, reinterpret_cast<const void *>(this), "XGameSaveFolder",
            []( XAsyncOp op, const XAsyncProviderData *data ) -> HRESULT
            {
                auto *s = static_cast<std::string *>(data->context);
                if (op == XAsyncOp::DoWork)
                {
                    ::XAsyncComplete( data->async, S_OK, s->size() + 1 );
                }
                else if (op == XAsyncOp::GetResult)
                {
                    if (data->bufferSize < s->size() + 1) return E_NOT_SUFFICIENT_BUFFER;
                    std::memcpy( data->buffer, s->c_str(), s->size() + 1 );
                }
                else if (op == XAsyncOp::Cleanup)
                {
                    delete s;
                }
                return S_OK;
            } );
        if (FAILED( hr ))
        {
            delete pathStr;
            return hr;
        }
        return ::XAsyncSchedule( async, 0 );
    }

    HRESULT WINAPI XGameSaveFilesGetFolderWithUiResult( XAsyncBlock *async, SIZE_T folderSize, char *folderResult ) override
    {
        if (!folderResult) return E_POINTER;
        return ::XAsyncGetResult( async, reinterpret_cast<const void *>(this), folderSize, folderResult, nullptr );
    }

    HRESULT WINAPI XGameSaveFilesGetRemainingQuota( XUserHandle userContext, const char *configurationId, INT64 *remainingQuota ) override
    {
        if (!remainingQuota) return E_POINTER;
        *remainingQuota = 256LL * 1024LL * 1024LL;
        return S_OK;
    }

private:
    std::atomic<LONG> ref{ 1 };
};

static XGameSaveImpl x_gamesave_impl_instance;
IXGameSaveImpl3 *x_gamesave_impl = &x_gamesave_impl_instance;
