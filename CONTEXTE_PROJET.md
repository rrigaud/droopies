# Contexte Projet — Droopies (macOS & iPadOS)

> Document de référence à lire en début de conversation pour reprendre le projet **Droopies** (`/Users/raph/Code/ANTIGRAVITY/Droopies`) avec l'historique complet des décisions techniques et ergonomiques déjà validées.

---

## 1. Identité du projet & Plateformes

- **Projet Xcode** : `Droopies.xcodeproj` (schéma et cible unique `Droopies`).
- **Plateformes supportées** : iPadOS `17.0+` (`TARGETED_DEVICE_FAMILY = 2`) et macOS `14.0+`, en Swift / SwiftUI natif (`SWIFT_VERSION = 5.0`).
- **Indépendance** : ce projet Swift natif est 100 % indépendant de l'ancien dossier prototype `Droopy` (anciennement `Droopy v4`) — aucune dépendance ni référence vers cet ancien dossier.

---

## 2. Règles produit & Contraintes à respecter impérativement

1. **Ne pas réintroduire l'ancien héritage `CORRIGE_`** :
   - Ne jamais renommer ni modifier les PDF sources en `CORRIGE_...` dans `Evaluations/A corriger`.
   - L'avancement et l'état terminé sont suivis uniquement via `Configuration/evaluations.json` (`EvaluationMetadata`), et les annotations restent éditables en fichiers **sidecar** jusqu'à la distribution finale.
2. **Conserver les autres Clouds dans l'UI** :
   - Laisser en place les écrans et références pour Nextcloud, OneDrive et Google Drive : ils seront travaillés après finalisation de Dropbox.
3. **Ne pas supprimer le code ou les vues inutilisées sans accord explicite** :
   - Conserver en l'état les composants existants non encore branchés ou historiques (ex. `QRCodeView.swift`, `KPICard.swift`, `PencilCanvasOverlay.swift`, `OCREngine.swift`, `StudentMatcher.swift`, etc.).
   - À noter : les étiquettes élèves avec QR codes (`Services/PDFEngine/StudentLabelsPDFGenerator.swift`) génèrent leurs QR codes directement via `CoreImage` (`CIFilterBuiltins`) dans `CGContext`, sans dépendre de `QRCodeView.swift`.
4. **Tests & Vérifications** :
   - Sauf demande contraire de l'utilisateur, vérifier les modifications par **compilation `xcodebuild`** (`platform=macOS` et `generic/platform=iOS Simulator`), sans lancer automatiquement l'app pour effectuer des clics de test simulés.

---

## 3. Architecture technique en place

### A. Stockage, Synchronisation & Démarrage
- **`ViewModels/AppState.swift` & `Views/Splash/SplashSetupView.swift`** :
  - `loadInitialData(onProgress:)` charge `settings.json`, `eleves.json`, `evaluations.json`, appelle une seule fois `refreshScans(forceCloud: false)` (qui exécute `OfflineSyncEngine.shared.performSync`), puis lance `prewarmScanThumbnails` pour préparer toutes les miniatures page 0 dans `PDFThumbnailMemoryCache` **avant** de fermer le SplashScreen.
  - `removeDistributedScan(relativePath:)` supprime le PDF source local et distant, le sidecar d'annotations et son entrée dans `Configuration/evaluations.json`.
  - `switchSourceFolder(to:)` purge également `Configuration/Annotations` du cache local avant de recharger.
- **`Services/Storage/LocalStorageProvider.swift`** :
  - `listContents(at:)` construit les chemins relatifs de façon déterministe à partir du dossier demandé (`"\(cleanBase)/\(fileURL.lastPathComponent)"`), évitant le bug `/var` vs `/private/var` sur iPad physique.
- **`Services/Storage/StorageManager.swift` & `Services/Storage/OfflineSyncEngine.swift`** :
  - Dossier dédié : `Configuration/Annotations/<rawFileName>.annotations.json`.
  - `syncAnnotationSidecars` synchronise bidirectionnellement selon `lastModified` (et n'envoie un sidecar local que si le PDF correspondant est présent dans `Evaluations/A corriger`).
- **`Services/Storage/DropboxStorageProvider.swift`** :
  - `listContents(at:)` décode `server_modified` / `client_modified` en `Date` (`CloudItem.modifiedAt`).
  - `listAccountFolders(at:)` et `createAccountFolder(at:)` utilisent `sendAuthorizedRequest` (rafraîchissement automatique en cas de `401`).
  - `uploadFile` suit la progression réelle octet par octet via `UploadProgressDelegate`.
- **`Views/Settings/AppSettingsView.swift`** :
  - `disconnectDropbox()` déconnecte le fournisseur actif, efface tokens/clé stockés, remet `lastScansCloudCheck = nil`, réinstalle un `DropboxStorageProvider` vierge et recharge `appState.loadInitialData()`.
- **`Views/Correction/Step2LoadingView.swift`** :
  - L'import `.fileImporter` copie immédiatement les PDF externes dans `temporaryDirectory` tant que `startAccessingSecurityScopedResource()` est actif.
- **`Views/Components/DroopiesMascotView.swift`** :
  - Conserve un décalage vertical `0` et une échelle `1.0` lorsque `isAnimated == false`.

### B. Chaîne complète d'annotations (Sidecar éditable → Aplatissement PDF)
- **Modèles (`Models/Evaluation.swift`)** : `StampDefinition`, `PlacedStampItem`, `PlacedTextItem`, `PageAnnotationPayload`, `ScanAnnotationSidecar`.
- **Coordonnées canoniques (`Views/Correction/Step1CorrectionStudioView.swift`)** :
  - Les tracés `PKDrawing` sur iPadOS sont convertis dans l'espace canonique `cropBox` de la `PDFPage` (`canonicalizeDrawing` / `denormalizeDrawing`), assurant un alignement exact entre orientations d'iPad, miniatures de la mosaïque, aperçu macOS et rendu final.
  - Les miniatures mosaïque (`PDFScanThumbnailView` + `PDFEngine.shared.renderPageThumbnail`) superposent les annotations page 0 du sidecar et affichent un état de secours (`"Aperçu indisponible"`) si un PDF est illisible.
  - Sur macOS, `InteractivePDFCanvasView` (`MacPDFPageNSView` + `PKDrawing` + tampons/textes interactifs) permet de visualiser et ajuster tampons/textes synchronisés depuis l'iPad.
- **Aplatissement à la distribution (`Services/PDFEngine/PDFEngine.swift` + `Views/Correction/Step4DistributionView.swift`)** :
  - `PDFEngine.shared.flattenAnnotations(onto:sidecar:outputURL:)` grave les pages vectorielles d'origine, les tracés `PKDrawing` et les tampons/textes CoreText dans un PDF temporaire unique.
  - Ce PDF aplati sert ensuite à la fois au découpage des copies élèves **et** à l'archivage / fusion rattrapage dans `Evaluations/Backup`, avant suppression du scan source et de son sidecar.

---

## 4. Ergonomie validée de l'Atelier de Correction (`Step1CorrectionStudioView.swift`)

- **Barre d'outils verticale flottante Liquid Glass** (déplaçable gauche ↔ droite pour gauchers/droitiers), inspirée de **PDF Expert** :
  - **Changement d'outil en 1 clic** (Stylet, Surligneur, Gomme) sans ouvrir de popover automatiquement.
  - **Pastille dépliée en dessous de l'outil actif** :
    - **Stylet** : rond de couleur active en dessous → clic sur le rond = popover unifié Couleur (6 disques) + Épaisseur (`1.5 → 12 pt`) + aperçu.
    - **Surligneur** : rond de couleur fluo en dessous → clic = choix couleur fluo + largeur.
    - **Gomme** : **rond gris neutre** (avec point central proportionnel au diamètre) → clic = slider réglé de **`20 pt` à `70 pt`** (`20, 30, 42, 56, 70 pt`) avec aperçu à taille réelle.
    - **Texte** et **Tampon** ouvrent directement leur popover d'édition/insertion (avec sélecteur de couleur intégré dans le popover Texte).
  - **Icônes vectorielles SwiftUI sur mesure** (`PDFExpertPenIcon`, `PDFExpertHighlighterIcon`, `PDFExpertEraserIcon`, `PDFExpertTextIcon`, `PDFExpertStampIcon`) affichant en direct la couleur sélectionnée sur la pointe/bande du Stylet et du Surligneur.
- **Double-tap Apple Pencil (2ᵉ gén. / Apple Pencil Pro)** :
  - `UIPencilInteraction` + `UIPencilInteractionDelegate` connecté sur le `UIScrollView`, mémorisant `previousTool` pour basculer instantanément Outil actif ↔ Gomme (ex. Surligneur ↔ Gomme) tout en respectant `UIPencilInteraction.preferredTapAction`.
- **Placement, centrage & transition de page PDF** :
  - `InteractivePDFCanvasView` est encapsulé dans un `GeometryReader` avec `.ignoresSafeArea(edges: [.horizontal, .bottom])` : la copie est centrée dès la frame 0 dans l'espace utile **sous** la barre de navigation du haut (sans fallback sur `UIScreen.main.bounds`, évitant le rétrécissement différé à l'ouverture).
  - `scrollView.contentInsetAdjustmentBehavior = .never` + remise à zéro de `contentOffset` dans `renderPage` pour empêcher le décalage élastique vers le bas.
  - Effet de transition au changement de page (~0,25 s, « copie qui glisse » via snapshot UIKit) conservé.

---

## 5. Pense-bête Signature & Mise en production

- Dans `Droopies.xcodeproj/project.pbxproj`, `CODE_SIGN_STYLE = Automatic`, `DEVELOPMENT_TEAM = ""` et `PRODUCT_BUNDLE_IDENTIFIER = fr.education.droopies` (l'utilisateur choisit son Team dans Xcode *Signing & Capabilities*).
- **Ordre recommandé pour une éventuelle sortie publique App Store avec Dropbox** :
  1. Activer `Enable additional users` dans la Dropbox App Console (autorise jusqu'à 50 comptes sans compte à rebours).
  2. Distribuer en privé via **TestFlight** (compte Apple Developer 99 \$/an, qui couvre aussi macOS, `.dmg` notariés et un nombre illimité d'apps).
  3. Soumettre **`Apply for Production`** à Dropbox *avant* le lancement public (avec captures/vidéo/lien TestFlight) pour lever définitivement la limite de 50/500 utilisateurs.
  4. Publier sur l'App Store (avec codes promo gratuits jusqu'à 100/version pour l'usage perso et les collègues).
