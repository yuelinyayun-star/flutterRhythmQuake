typedef CencNativeCmtRequest = ({Uri uri, String mode, String review});

/// The explicitly selected CENC HTML CMT candidate has no usable ABI.
final class CencCmtNativeUnavailable extends StateError {
  CencCmtNativeUnavailable(super.message);
}
