# Rituel

App skincare perso (WKWebView) + widget iOS « Ce soir ».

- `App/` : app (Objective-C) qui affiche `App/www/index.html`, icône claire / sombre / teintée.
- `Widget/` : extension WidgetKit (SwiftUI) : petit, moyen, écran verrouillé.
- GitHub Actions compile un `.ipa` non signé à chaque push (onglet Actions → artefact `Rituel-ipa`), à installer avec Sideloadly ou AltStore.
