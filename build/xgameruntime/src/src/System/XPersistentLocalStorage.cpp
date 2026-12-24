/*
 * Xbox Game runtime Library
 *  GDK Component: XPersistentLocalStorage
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
#include <cstring>
#include <filesystem>
#include <string>

static std::string GetPlsDir()
{
    char appData[MAX_PATH] = {};
    if (!GetEnvironmentVariableA( "LOCALAPPDATA", appData, MAX_PATH ))
        std::strcpy( appData, "C:\\Users\\Public" );
    std::filesystem::path p = std::filesystem::path( appData ) / "Madeira" / "XboxPLS";
    std::error_code ec;
    std::filesystem::create_directories( p, ec );
    return p.string();
}

class XPersistentLocalStorageImpl : public IXPersistentLocalStorageImpl3
{
public:
    HRESULT WINAPI QueryInterface( REFIID iid, void **out ) noexcept override
    {
        if (!out) return E_POINTER;
        *out = nullptr;
        if ( iid == __uuidof( IUnknown ) ||
             iid == __uuidof( IInspectable ) ||
             iid == __uuidof( IAgileObject ) ||
             iid == __uuidof( IXPersistentLocalStorageImpl ) ||
             iid == __uuidof( IXPersistentLocalStorageImpl2 ) ||
             iid == __uuidof( IXPersistentLocalStorageImpl3 ) )
        {
            AddRef();
            *out = static_cast<IXPersistentLocalStorageImpl3 *>(this);
            return S_OK;
        }
        return E_NOINTERFACE;
    }

    ULONG WINAPI AddRef() noexcept override { return static_cast<ULONG>(++ref); }
    ULONG WINAPI Release() noexcept override { return static_cast<ULONG>(--ref); }

    HRESULT WINAPI XPersistentLocalStorageGetPathSize( SIZE_T *pathSize ) override
    {
        if (!pathSize) return E_POINTER;
        *pathSize = GetPlsDir().size() + 1;
        return S_OK;
    }

    HRESULT WINAPI XPersistentLocalStorageGetPath( SIZE_T pathSize, char *path, SIZE_T *pathUsed ) override
    {
        std::string dir = GetPlsDir();
        SIZE_T needed = dir.size() + 1;
        if (pathUsed) *pathUsed = needed;
        if (!path || pathSize < needed) return E_NOT_SUFFICIENT_BUFFER;
        std::memcpy( path, dir.c_str(), needed );
        return S_OK;
    }

    HRESULT WINAPI XPersistentLocalStorageGetSpaceInfo( XPersistentLocalStorageSpaceInfo *info ) override
    {
        if (!info) return E_POINTER;
        info->availableFreeBytes = 10ULL * 1024ULL * 1024ULL * 1024ULL;
        info->totalFreeBytes = info->availableFreeBytes;
        info->usedBytes = 0;
        info->totalBytes = info->availableFreeBytes;
        return S_OK;
    }

    HRESULT WINAPI XPersistentLocalStoragePromptUserForSpaceAsync( UINT64 requestedBytes, XAsyncBlock *asyncBlock ) override
    {
        if (!asyncBlock) return E_INVALIDARG;
        HRESULT hr = ::XAsyncBegin( asyncBlock, nullptr, reinterpret_cast<const void *>(this), "XPlsSpace",
            []( XAsyncOp op, const XAsyncProviderData *data ) -> HRESULT
            {
                if (op == XAsyncOp::DoWork) ::XAsyncComplete( data->async, S_OK, 0 );
                return S_OK;
            } );
        if (FAILED( hr )) return hr;
        return ::XAsyncSchedule( asyncBlock, 0 );
    }

    HRESULT WINAPI XPersistentLocalStoragePromptUserForSpaceResult( XAsyncBlock *asyncBlock ) override
    {
        return ::XAsyncGetStatus( asyncBlock, FALSE );
    }

    HRESULT WINAPI XPersistentLocalStorageMountForPackage( const char *packageIdentifier, XPackageMountHandle *mountHandle ) override
    {
        if (!mountHandle) return E_POINTER;
        *mountHandle = nullptr;
        return E_NOTIMPL;
    }

private:
    std::atomic<LONG> ref{ 1 };
};

static XPersistentLocalStorageImpl x_pls_impl_instance;
IXPersistentLocalStorageImpl3 *x_pls_impl = &x_pls_impl_instance;
