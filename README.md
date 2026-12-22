<p align="center">
  <img src="docs/assets/app-icon.png" alt="Logo Droopies" width="120" style="border-radius: 26px;">
</p>

<h1 align="center">Droopies</h1>

<p align="center">
  <strong>Studio natif de correction PDF & retour élèves pour enseignants (iPadOS & macOS)</strong><br>
  <em>« Grâce à Droopies, j'en viens presque à aimer corriger mes copies… »</em>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/iPadOS-17%2B-0ea5e9?style=flat-square&logo=apple" alt="iPadOS 17+">
  <img src="https://img.shields.io/badge/macOS-14%2B-1e293b?style=flat-square&logo=apple" alt="macOS 14+">
  <img src="https://img.shields.io/badge/Swift-SwiftUI-f97316?style=flat-square&logo=swift" alt="SwiftUI">
  <img src="https://img.shields.io/badge/Cloud-Dropbox%20%7C%20Google%20Drive%20%7C%20Nextcloud-10b981?style=flat-square" alt="Multi-Cloud">
  <img src="https://img.shields.io/badge/Langues-6-8b5cf6?style=flat-square" alt="6 langues">
  <img src="https://img.shields.io/badge/Licence-GPLv3-64748b?style=flat-square" alt="GPLv3">
</p>

<p align="center">
  <a href="https://rrigaud.github.io/droopies/"><strong>🌐 Site vitrine</strong></a> ·
  <a href="https://rrigaud.github.io/droopies/privacy.html">Politique de confidentialité</a> ·
  <a href="https://rrigaud.github.io/droopies/support.html">Support & FAQ</a>
</p>

---

## Aperçu

<table>
  <tr>
    <td align="center" width="50%">
      <img src="docs/assets/img/ipad-evaluations.jpg" alt="Mosaïque des évaluations sur iPad" width="100%">
      <br><sub><strong>Mosaïque des évaluations (iPadOS)</strong> — filtres, recherche et progression</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/assets/img/ipad-correction-corrigee.jpg" alt="Copie corrigée à 100 % sur iPad" width="100%">
      <br><sub><strong>Studio de correction (100 %)</strong> — tampons, stickers et bouton Distribuer vert</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img src="docs/assets/img/ipad-portail.jpg" alt="Portail Élèves chiffré AES-256" width="100%">
      <br><sub><strong>Portail Élèves AES-256</strong> — aperçu en direct et mode mot de passe seul</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/assets/img/mac-correction.jpg" alt="Atelier de correction sur macOS" width="100%">
      <br><sub><strong>Atelier natif sur macOS</strong> — mêmes annotations synchronisées via sidecar</sub>
    </td>
  </tr>
</table>

---

## ✨ Fonctionnalités principales

- **✍️ Annotation Apple Pencil & Outils manuscrits** : stylet, surligneur, effaceur, zones de texte avec **polices manuscrites embarquées** (*Homemade Apple, Caveat, Kalam, Dancing Script, Patrick Hand*), **tampons personnalisables** avec contours à main levée et **stickers PNG** réordonnables.
- **☁️ Multi-Cloud & Cache Hors-Ligne** : connexion directe à **Dropbox**, **Google Drive** (scope restreint non sensible `drive.file`) et **Nextcloud / Nuage Éducation** (WebDAV), avec profils multi-comptes et synchronisation automatique en arrière-plan.
- **⚡ Fichiers Sidecar légers** : les annotations sont sauvegardées dans `Configuration/Annotations/*.annotations.json` — synchronisation quasi instantanée entre iPad et Mac sans réécrire à chaque trait les gros PDF.
- **🔐 Portail Élèves chiffré AES-GCM 256 bits** : génération en 1 clic d'un portail web statique autonome (HTML / CSS / WebCrypto JS), personnalisable (*Émeraude* / *Azur*, titre, icône), avec option **mot de passe seul** (pratique pour les parents et le RGPD).
- **🏷️ Gestion des élèves, CSV & QR Codes** : import CSV guidé avec détection de doublons, génération de mots de passe mémorisables, planches d'**étiquettes QR** et **mémo enseignant** PDF.
- **🎯 Mode Démo 100 % local intégré** : découverte en 1 clic sans compte Cloud grâce à un bac à sable local isolé contenant **5 classes fictives (138 personnalités historiques décédées)** et **5 évaluations PDF de 2 pages par élève** déjà annotées de façon interactive.
- **🌍 Multilingue (6 langues)** : Français (France), Français (Canada), English, Español, Italiano et Deutsch.

---

## 🧭 Le workflow en 4 étapes

1. **Import & Mosaïque** — Déposez vos paquets PDF dans `Evaluations/A corriger/`. Filtrez par classe ou statut (*À corriger, En cours, Corrigées*) et reprenez instantanément là où vous vous êtes arrêté.
2. **Correction annotée** — Annotez au stylet ou au doigt, posez vos tampons favoris et commentaires manuscrits. Le bouton **Distribuer** passe au vert dès que l'évaluation atteint 100 %.
3. **Découpage & Identification** — Associez chaque copie à un élève (avec assistance OCR locale Apple Vision) et saisissez les notes rapidement. Export CSV ou copier-coller riche vers Excel, Numbers ou Notion.
4. **Distribution & Portail** — Chaque élève reçoit son PDF dans son dossier Cloud dédié, avec archivage Backup automatique et portail web chiffré prêt à publier.

---

## 🔒 Confidentialité & RGPD

- **Zéro serveur tiers** : Droopies communique uniquement avec le stockage Cloud choisi par l'enseignant (ou reste en local en mode Démo).
- **Zéro traceur, zéro publicité, zéro télémétrie** (`NSPrivacyTracking = false`, manifeste `Resources/PrivacyInfo.xcprivacy` inclus).
- **Chiffrement côté client** : les données d'accès du portail web élèves sont chiffrées en **AES-GCM 256 bits** (PBKDF2 SHA-256).

---

## 📁 Structure du projet

```text
Droopies/
├── App/                  # Point d'entrée SwiftUI (@main DroopiesApp.swift)
├── Models/               # Modèles métier, réglages et moteur L10n (6 langues)
├── Services/
│   ├── Demo/             # Générateur local du mode Démo (138 élèves, 5 PDF vectoriels)
│   ├── Network/          # Surveillance réseau (NetworkMonitor)
│   ├── OCREngine/        # Reconnaissance locale Apple Vision & matching élèves
│   ├── PDFEngine/        # Découpage PDF, étiquettes QR et mémo enseignant
│   ├── PortalEngine/     # Générateur de portail web statique chiffré AES-256
│   └── Storage/          # Local, Dropbox, Google Drive, Nextcloud & sync hors-ligne
├── ViewModels/           # État global réactif (@Observable AppState)
├── Views/                # Interfaces natives SwiftUI (iPadOS & macOS)
├── Resources/            # Assets, polices manuscrites, stickers PNG, Info.plist, PrivacyInfo.xcprivacy
└── docs/                 # Site vitrine GitHub Pages (index.html, privacy.html, support.html)
```

---

## 🛠️ Pré-requis techniques

- **iPadOS 17.0+** (optimisé pour iPad avec Apple Pencil)
- **macOS 14.0+** (Sonoma / Sequoia)
- **Xcode 16+** (Swift 6)

---

## 📄 Licence

Distribué sous licence **GNU General Public License v3.0 (GPLv3)**.  
Consultez le fichier [LICENSE](LICENSE) pour plus de détails.
