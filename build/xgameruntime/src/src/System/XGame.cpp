/*
 * Xbox Game runtime Library
 *  GDK Component: XGame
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
#include <cstdlib>

class XGameImpl : public IXGameImpl3
{
public:
    HRESULT WINAPI QueryInterface( REFIID iid, void **out ) noexcept override
    {
        if (!out) return E_POINTER;
        *out = nullptr;
        if ( iid == __uuidof( IUnknown ) ||
             iid == __uuidof( IInspectable ) ||
             iid == __uuidof( IAgileObject ) ||
             iid == __uuidof( IXGameImpl ) ||
             iid == __uuidof( IXGameImpl2 ) ||
             iid == __uuidof( IXGameImpl3 ) )
        {
            AddRef();
            *out = static_cast<IXGameImpl3 *>(this);
            return S_OK;
        }
        return E_NOINTERFACE;
    }

    ULONG WINAPI AddRef() noexcept override { return static_cast<ULONG>(++ref); }
    ULONG WINAPI Release() noexcept override { return static_cast<ULONG>(--ref); }

    HRESULT WINAPI XGameGetXboxTitleId( UINT32 *titleId ) override
    {
        if (!titleId) return E_POINTER;
        char buf[32] = {};
        if (GetEnvironmentVariableA( "MADEIRA_XBOX_TITLE_ID", buf, sizeof( buf ) ) > 0 && buf[0])
        {
            *titleId = static_cast<UINT32>(std::strtoul( buf, nullptr, 0 ));
            return S_OK;
        }
        *titleId = 0x00000001;
        return S_OK;
    }

    void WINAPI XLaunchNewGame( const char *exePath, const char *args, XUserHandle defaultUser ) override
    {
    }

    HRESULT WINAPI XLaunchRestartOnCrash( const char *args, UINT32 reserved ) override
    {
        return S_OK;
    }

private:
    std::atomic<LONG> ref{ 1 };
};

static XGameImpl x_game_impl_instance;
IXGameImpl3 *x_game_impl = &x_game_impl_instance;
