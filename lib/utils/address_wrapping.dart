/// [address], a name or a link such as `blog_acme.ar.io` or
/// `ardrive.net/abc…xyz`, set to wrap only after a dot or a slash: never at
/// a hyphen inside one of its parts, which would split a name in two, nor
/// inside a shortened ID.
///
/// For display only: the text carries invisible break marks, so copy and
/// open the address itself, not this.
String wrapAddressAtParts(String address) => address
    // A word joiner after a hyphen: no break there.
    .replaceAll('-', '-\u2060')
    // A zero-width space after a dot: a break there when one is needed.
    // Dots in a row are an ellipsis, as is "…": word joiners hold a
    // shortened ID ("abc...xyz") whole.
    .replaceAllMapped(
      RegExp(r'\.{2,}|\u2026'),
      (m) => '\u2060${m[0]!.split('').join('\u2060')}\u2060',
    )
    .replaceAllMapped(RegExp(r'\.(?!\u2060)'), (_) => '.\u200B')
    // And after a slash, which on its own does not break before a digit
    // ("ardrive.net/1abc..."); never inside "//".
    .replaceAllMapped(RegExp(r'(?<!/)/(?![/\u2060])'), (_) => '/\u200B');
