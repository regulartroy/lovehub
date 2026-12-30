/// Opens an external sign-in page (Spotify / Sonos) for account linking.
/// Non-web platforms have no browser hook here; returns false.
bool openKioskLinkPage(String url) => false;

/// Clears a direct /kiosk path when leaving the kiosk on the web.
void clearKioskPath() {}
