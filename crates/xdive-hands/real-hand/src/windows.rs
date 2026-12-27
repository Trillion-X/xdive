//! Windows Hello's own box. **Type-checked only: nobody has run this yet.** The README says what to try.

use crate::{Answer, Ask, PATIENCE};
use std::sync::mpsc::channel;
use std::time::Duration;
use windows::core::{factory, Result, RuntimeType, HSTRING};
use windows::Security::Credentials::UI::{
    UserConsentVerificationResult as Said, UserConsentVerifier, UserConsentVerifierAvailability as Hello,
};
use windows::Win32::Foundation::{HWND, RPC_E_CHANGED_MODE};
use windows::Win32::System::WinRT::{
    IUserConsentVerifierInterop, RoInitialize, RoUninitialize, RO_INIT_MULTITHREADED,
};
use windows_future::IAsyncOperation;
use Answer::{Approved, NoWay, Refused};

/// Ensures WinRT is initialized on fresh background threads (callers must not call `ask` on their UI thread).
struct RoGuard(bool);

impl RoGuard {
    fn init() -> Result<Self> {
        // Safe: matched with `RoUninitialize` on Drop only when this call succeeded.
        match unsafe { RoInitialize(RO_INIT_MULTITHREADED) } {
            Ok(()) => Ok(Self(true)),
            Err(e) if e.code() == RPC_E_CHANGED_MODE => Ok(Self(false)),
            Err(e) => Err(e),
        }
    }
}

impl Drop for RoGuard {
    fn drop(&mut self) {
        if self.0 {
            // Safe: pairs with a successful `RoInitialize` on this thread.
            unsafe { RoUninitialize() };
        }
    }
}

pub fn ask(ask: &Ask) -> Answer {
    show(ask).unwrap_or_else(|e| NoWay(format!("Windows Hello did not open: {e}")))
}

fn show(ask: &Ask) -> Result<Answer> {
    if ask.window == 0 {
        return Ok(NoWay("The box needs a window of xDive's to belong to.".into()));
    }
    let _ro = RoGuard::init()?;
    let Some(can) = wait(&UserConsentVerifier::CheckAvailabilityAsync()?, Duration::from_secs(10))? else {
        return Ok(NoWay("Windows Hello didn't answer.".into()));
    };
    if can != Hello::Available {
        return Ok(NoWay(no_way(can).into()));
    }
    let verifier = factory::<UserConsentVerifier, IUserConsentVerifierInterop>()?;
    let window = HWND(ask.window as *mut _);
    // Safety: a window that is gone is an error here, not a crash.
    let asked: IAsyncOperation<Said> = unsafe { verifier.RequestVerificationForWindowAsync(window, &HSTRING::from(ask.words))? };
    let Some(said) = wait(&asked, PATIENCE)? else {
        return Ok(Refused("Nobody answered.".into()));
    };
    Ok(match said {
        Said::Verified => Approved,
        Said::Canceled => Refused("The box was closed.".into()),
        Said::RetriesExhausted => Refused("It was tried too often.".into()),
        Said::DeviceNotPresent => NoWay(no_way(Hello::DeviceNotPresent).into()),
        Said::NotConfiguredForUser => NoWay(no_way(Hello::NotConfiguredForUser).into()),
        Said::DisabledByPolicy => NoWay(no_way(Hello::DisabledByPolicy).into()),
        _ => NoWay(no_way(Hello::DeviceBusy).into()),
    })
}

/// None when it took longer than `most`.
fn wait<T: RuntimeType + Send + 'static>(asked: &IAsyncOperation<T>, most: Duration) -> Result<Option<T>> {
    let (done, over) = channel();
    asked.when(move |said| {
        let _ = done.send(said);
    })?;
    let Ok(said) = over.recv_timeout(most) else {
        let _ = asked.Cancel();
        return Ok(None);
    };
    said.map(Some)
}

fn no_way(can: Hello) -> &'static str {
    match can {
        Hello::DeviceNotPresent | Hello::NotConfiguredForUser => {
            "Windows Hello isn't set up. A PIN is enough: Settings, Accounts, Sign-in options."
        }
        Hello::DisabledByPolicy => "Whoever manages this computer turned Windows Hello off.",
        _ => "Windows Hello is busy.",
    }
}
