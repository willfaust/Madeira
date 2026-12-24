/*
 * Xbox Game runtime Library
 *  GDK Component: XSystem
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

static HRESULT CopyStringOut( const char *src, INT32 bufSize, char *dst, SIZE_T *used )
{
    SIZE_T needed = std::strlen( src ) + 1;
    if (used) *used = needed;
    if (!dst || bufSize <= 0) return E_NOT_SUFFICIENT_BUFFER;
    if (static_cast<SIZE_T>(bufSize) < needed)
    {
        std::memcpy( dst, src, static_cast<SIZE_T>(bufSize - 1) );
        dst[bufSize - 1] = '\0';
        return E_NOT_SUFFICIENT_BUFFER;
    }
    std::memcpy( dst, src, needed );
    return S_OK;
}

class XSystemImpl : public IXSystemImpl5
{
public:
    HRESULT WINAPI QueryInterface( REFIID iid, void **out ) noexcept override
    {
        if (!out) return E_POINTER;
        *out = nullptr;
        if ( iid == __uuidof( IUnknown ) ||
             iid == __uuidof( IInspectable ) ||
             iid == __uuidof( IAgileObject ) ||
             iid == __uuidof( IXSystemImpl ) ||
             iid == __uuidof( IXSystemImpl2 ) ||
             iid == __uuidof( IXSystemImpl3 ) ||
             iid == __uuidof( IXSystemImpl4 ) ||
             iid == __uuidof( IXSystemImpl5 ) )
        {
            AddRef();
            *out = static_cast<IXSystemImpl5 *>(this);
            return S_OK;
        }
        return E_NOINTERFACE;
    }

    ULONG WINAPI AddRef() noexcept override { return static_cast<ULONG>(++ref); }
    ULONG WINAPI Release() noexcept override { return static_cast<ULONG>(--ref); }

    HRESULT WINAPI XSystemGetConsoleId( INT32 consoleIdSize, char *consoleId, SIZE_T *consoleIdUsed ) override
    {
        return CopyStringOut( "00000000.00000000.00000000.00000000.00000001", consoleIdSize, consoleId, consoleIdUsed );
    }

    HRESULT WINAPI XSystemGetXboxLiveSandboxId( INT32 sandboxIdSize, char *sandboxId, SIZE_T *sandboxIdUsed ) override
    {
        return CopyStringOut( "RETAIL", sandboxIdSize, sandboxId, sandboxIdUsed );
    }

    HRESULT WINAPI XSystemGetAppSpecificDeviceId( INT32 appSpecificDeviceIdSize, char *appSpecificDeviceId, SIZE_T *appSpecificDeviceIdUsed ) override
    {
        return CopyStringOut( "4d616465-6972-6158-626f-784465766963", appSpecificDeviceIdSize, appSpecificDeviceId, appSpecificDeviceIdUsed );
    }

    HRESULT WINAPI XSystemHandleTrack( XSystemHandleCallback callback, void *context ) override
    {
        return S_OK;
    }

    BOOLEAN WINAPI XSystemIsHandleValid( XSystemHandle handle ) override
    {
        return handle != nullptr;
    }

    void WINAPI XSystemAllowFullDownloadBandwidth( BOOLEAN enable ) override
    {
    }

private:
    std::atomic<LONG> ref{ 1 };
};

class XSystemAnalyticsImpl : public IXSystemAnalyticsImpl
{
public:
    HRESULT WINAPI QueryInterface( REFIID iid, void **out ) noexcept override
    {
        if (!out) return E_POINTER;
        *out = nullptr;
        if ( iid == __uuidof( IUnknown ) ||
             iid == __uuidof( IInspectable ) ||
             iid == __uuidof( IAgileObject ) ||
             iid == __uuidof( IXSystemAnalyticsImpl ) )
        {
            AddRef();
            *out = static_cast<IXSystemAnalyticsImpl *>(this);
            return S_OK;
        }
        return E_NOINTERFACE;
    }

    ULONG WINAPI AddRef() noexcept override { return static_cast<ULONG>(++ref); }
    ULONG WINAPI Release() noexcept override { return static_cast<ULONG>(--ref); }

    XSystemAnalyticsInfo *WINAPI XSystemGetAnalyticsInfo( XSystemAnalyticsInfo *ret ) override
    {
        if ( !ret ) return nullptr;
        *ret = {};
        ret->osVersion.major = 10;
        ret->osVersion.minor = 0;
        ret->osVersion.build = 19045;
        ret->hostingOsVersion = ret->osVersion;
        std::strcpy( ret->family, "Windows.Desktop" );
        std::strcpy( ret->form, "Desktop" );
        return ret;
    }

private:
    std::atomic<LONG> ref{ 1 };
};

static XSystemImpl x_system_impl_instance;
IXSystemImpl5 *x_system_impl = &x_system_impl_instance;

static XSystemAnalyticsImpl x_system_analytics_impl_instance;
IXSystemAnalyticsImpl *x_system_analytics_impl = &x_system_analytics_impl_instance;
