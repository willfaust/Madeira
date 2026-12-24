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
#include <atomic>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <set>
#include <string>
#include <vector>

#ifndef E_GS_CONTAINER_NOT_IN_SYNC
#define E_GS_CONTAINER_NOT_IN_SYNC     _HRESULT_TYPEDEF_(0x80830006L)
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
    if (configurationId && *configurationId)
        p /= configurationId;
    else
        p /= "default";
    std::error_code ec;
    fs::create_directories( p, ec );
    return p;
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

    HRESULT WINAPI XGameSaveSubmitUpdate( XGameSaveUpdateHandle updateContext ) override
    {
        if (!updateContext || !updateContext->container) return E_INVALIDARG;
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

    HRESULT WINAPI XGameSaveSubmitUpdateAsync( XGameSaveUpdateHandle updateContext, XAsyncBlock *async ) override
    {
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
