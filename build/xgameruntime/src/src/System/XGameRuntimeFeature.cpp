/*
 * Xbox Game runtime Library
 *  GDK Component: XGameRuntimeFeature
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
#include "QueuedEvents.h"
#include <atomic>

class XGameRuntimeFeatureImpl : public IXGameRuntimeFeatureImpl
{
public:
    HRESULT WINAPI QueryInterface( REFIID iid, void **out ) noexcept override
    {
        if (!out) return E_POINTER;
        *out = nullptr;

        if ( iid == __uuidof( IUnknown ) ||
             iid == __uuidof( IInspectable ) ||
             iid == __uuidof( IAgileObject ) ||
             iid == __uuidof( IXGameRuntimeFeatureImpl ) )
        {
            AddRef();
            *out = static_cast<IXGameRuntimeFeatureImpl *>(this);
            return S_OK;
        }

        FIXME( "%s not implemented, returning E_NOINTERFACE.\n", debugstr_guid( &iid ) );
        return E_NOINTERFACE;
    }

    ULONG WINAPI AddRef() noexcept override
    {
        return static_cast<ULONG>(++ref);
    }

    ULONG WINAPI Release() noexcept override
    {
        return static_cast<ULONG>(--ref);
    }

    BOOLEAN WINAPI XGameRuntimeIsFeatureAvailable( XGameRuntimeFeature feature ) override
    {
        TRACE( "feature %u\n", static_cast<unsigned>(feature) );
        switch (feature)
        {
            case XGameRuntimeFeature::XAppCapture:
            case XGameRuntimeFeature::XGameStreaming:
            case XGameRuntimeFeature::XLauncher:
            case XGameRuntimeFeature::XPackage:
            case XGameRuntimeFeature::XSpeechSynthesizer:
            case XGameRuntimeFeature::XGameEvent:
                return FALSE;
            case XGameRuntimeFeature::XStore:
            {
                static std::atomic<bool> told{ false };
                if (!told.exchange( true )) MadeiraXboxLog( "[xbox-store] game asked if there is a store: %s", MadeiraXboxStoreOn() ? "yes" : "no" );
                return MadeiraXboxStoreOn();
            }
            default:
                return TRUE;
        }
    }

private:
    std::atomic<LONG> ref{ 1 };
};

static XGameRuntimeFeatureImpl x_gameruntime_feature_impl_instance;
IXGameRuntimeFeatureImpl *x_gameruntime_feature_impl = &x_gameruntime_feature_impl_instance;
