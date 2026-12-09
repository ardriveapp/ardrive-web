/// [address], a name or a link such as `blog_acme.ar.io` or
/// `ardrive.net/abc…xyz`, set to wrap only after a dot or a slash: never at
/// a hyphen inside one of its parts, which would split a name in two.
///
/// For display only: the text carries invisible break marks, so copy and
/// open the address itself, not this.
String wrapAddressAtParts(String address) => address
    // A word joiner after a hyphen: no break there.
    .replaceAll('-', '-⁠')
    // A zero-width space after a dot: a break there when one is needed.
    .replaceAll('.', '.​');
