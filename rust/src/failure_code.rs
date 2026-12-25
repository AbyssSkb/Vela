use std::{fmt::Display, io};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum FailureCode {
    Cancelled,
    Declined,
    SaveFailed,
    PairingDeclined,
    PermissionDenied,
    StorageFull,
    SourceChanged,
    Network,
    Timeout,
    NodeClosed,
    ResultUnknown,
}

#[derive(Debug)]
struct CodedFailure {
    code: FailureCode,
    description: String,
}

impl Display for CodedFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "[vela:{}] {}", self.code.as_str(), self.description)
    }
}

impl std::error::Error for CodedFailure {}

impl FailureCode {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Cancelled => "cancelled",
            Self::Declined => "declined",
            Self::SaveFailed => "save_failed",
            Self::PairingDeclined => "pairing_declined",
            Self::PermissionDenied => "permission_denied",
            Self::StorageFull => "storage_full",
            Self::SourceChanged => "source_changed",
            Self::Network => "network",
            Self::Timeout => "timeout",
            Self::NodeClosed => "node_closed",
            Self::ResultUnknown => "result_unknown",
        }
    }

    pub(crate) fn error(self, description: impl Display) -> anyhow::Error {
        // The bridge transports anyhow text; only this prefix is a caller contract.
        anyhow::Error::new(CodedFailure {
            code: self,
            description: description.to_string(),
        })
    }

    pub(crate) fn of(error: &anyhow::Error) -> Option<Self> {
        error
            .downcast_ref::<CodedFailure>()
            .map(|failure| failure.code)
    }

    pub(crate) fn io(self, error: io::Error, description: &str) -> anyhow::Error {
        let code = match error.kind() {
            io::ErrorKind::PermissionDenied | io::ErrorKind::ReadOnlyFilesystem => {
                Self::PermissionDenied
            }
            io::ErrorKind::StorageFull => Self::StorageFull,
            _ => self,
        };
        code.error(format_args!("{description}: {error}"))
    }
}

#[cfg(test)]
mod tests {
    use super::FailureCode;

    #[test]
    fn machine_codes_do_not_depend_on_the_description() {
        for (kind, code) in [
            (FailureCode::Cancelled, "cancelled"),
            (FailureCode::Declined, "declined"),
            (FailureCode::SaveFailed, "save_failed"),
            (FailureCode::PairingDeclined, "pairing_declined"),
            (FailureCode::PermissionDenied, "permission_denied"),
            (FailureCode::StorageFull, "storage_full"),
            (FailureCode::SourceChanged, "source_changed"),
            (FailureCode::Network, "network"),
            (FailureCode::Timeout, "timeout"),
            (FailureCode::NodeClosed, "node_closed"),
            (FailureCode::ResultUnknown, "result_unknown"),
        ] {
            assert_eq!(
                kind.error("changed wording").to_string(),
                format!("[vela:{code}] changed wording")
            );
        }
    }

    #[test]
    fn storage_io_errors_preserve_recovery_categories() {
        use std::io::{Error, ErrorKind};
        for (kind, expected) in [
            (ErrorKind::PermissionDenied, FailureCode::PermissionDenied),
            (ErrorKind::ReadOnlyFilesystem, FailureCode::PermissionDenied),
            (ErrorKind::StorageFull, FailureCode::StorageFull),
            (ErrorKind::Other, FailureCode::SaveFailed),
        ] {
            let error = FailureCode::SaveFailed.io(Error::from(kind), "write failed");
            assert_eq!(FailureCode::of(&error), Some(expected));
        }
    }
}
