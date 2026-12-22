//
//  DemoDataGenerator.swift
//  Droopies
//
//  Génère un espace de démonstration 100 % local (isolé du cache Cloud réel) :
//  - 5 classes fictives (4e1, 4e3, 3e1, 3e2, 3e5) = 138 personnalités historiques décédées
//  - 5 évaluations PDF vectorielles (2 pages A4 par élève) avec réponses manuscrites simulées
//  - Annotations interactives pré-placées via sidecar JSON (tampons intégrés, stickers PNG, textes manuscrits)
//

import Foundation
import CoreGraphics
import CoreText
import ImageIO
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

public enum DemoDataGenerator {

    // MARK: - Emplacement isolé du bac à sable Démo

    public static var demoRootURL: URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
        return base.appendingPathComponent("DroopiesDemo", isDirectory: true)
    }

    public static var isDemoModeSaved: Bool {
        get { UserDefaults.standard.bool(forKey: "droopies_is_demo_mode") }
        set { UserDefaults.standard.set(newValue, forKey: "droopies_is_demo_mode") }
    }

    public static var hasDemoData: Bool {
        let studentsURL = demoRootURL.appendingPathComponent("Configuration/eleves.json")
        return FileManager.default.fileExists(atPath: studentsURL.path)
    }

    // MARK: - Point d'entrée principal

    public static func generateIfNeededOrReset(
        reset: Bool,
        language: AppSettings.AppLanguage,
        preferredTheme: AppSettings.ThemeMode,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> URL {
        let root = demoRootURL
        let fm = FileManager.default

        if reset && fm.fileExists(atPath: root.path) {
            try? fm.removeItem(at: root)
        }

        if !reset && hasDemoData {
            onProgress?(1.0, L10n.t(.demoLoadingTitle, lang: language))
            return root
        }

        onProgress?(0.05, L10n.t(.demoLoadingSubtitle, lang: language))

        let folders = [
            "Configuration",
            "Configuration/Annotations",
            "Configuration/Stickers",
            "Evaluations/A corriger",
            "Evaluations/Backup",
            "Eleves",
            "Exports",
            "Portail"
        ]
        for rel in folders {
            try fm.createDirectory(at: root.appendingPathComponent(rel), withIntermediateDirectories: true)
        }

        // Enregistrement des polices manuscrites embarquées (sécurisé / idempotent)
        registerBundledFonts()

        // 1. Génération des 138 élèves historiques dans 5 classes
        let students = buildDemoStudents(language: language)
        try writeJSON(students, to: root.appendingPathComponent("Configuration/eleves.json"), isoDates: false)

        // 2. Réglages portail propres (conserve la langue et le thème courants)
        var settings = AppSettings()
        settings.language = language
        settings.preferredTheme = preferredTheme
        settings.activeStorageProvider = .local
        settings.portalTitle = L10n.t(.portalPreviewDefaultTitle, lang: language)
        settings.portalSubtitle = L10n.t(.portalPreviewDefaultSubtitle, lang: language)
        settings.portalUseStudentLogin = true
        settings.portalUrl = "https://demo.droopies.app"
        try writeJSON(settings, to: root.appendingPathComponent("Configuration/settings.json"), isoDates: false)

        // 3. Définition des 5 évaluations
        let specs = buildEvaluationSpecs(language: language)
        let byClass = Dictionary(grouping: students, by: { $0.classe })
        var metadata: [String: EvaluationMetadata] = [:]

        for (idx, spec) in specs.enumerated() {
            let classStudents = (byClass[spec.className] ?? []).sorted { $0.name < $1.name }
            let totalPages = classStudents.count * 2
            let pdfURL = root
                .appendingPathComponent("Evaluations/A corriger")
                .appendingPathComponent(spec.fileName)

            let progressStart = 0.12 + Double(idx) * 0.17
            onProgress?(progressStart, "\(spec.className) — \(spec.subject)...")

            try renderEvaluationPDF(
                spec: spec,
                students: classStudents,
                to: pdfURL
            )

            // Progression & Annotations interactives pré-remplies
            let annotatedPages = min(totalPages, spec.initialAnnotatedPages(totalPages: totalPages))
            let isCompleted = annotatedPages >= totalPages && totalPages > 0

            metadata[spec.fileName] = EvaluationMetadata(
                totalPages: totalPages,
                lastViewedPage: max(1, min(totalPages, annotatedPages)),
                maxAnnotatedPage: annotatedPages,
                isCompleted: isCompleted ? true : nil,
                lastModified: Date().addingTimeInterval(-Double(idx) * 3600)
            )

            if annotatedPages > 0 {
                let sidecar = buildDemoSidecar(
                    spec: spec,
                    students: classStudents,
                    annotatedPages: annotatedPages,
                    language: language
                )
                let sidecarURL = root
                    .appendingPathComponent(StorageManager.annotationsRelativePath(for: spec.fileName))
                try writeJSON(sidecar, to: sidecarURL, isoDates: true)
            }
        }

        try writeJSON(metadata, to: root.appendingPathComponent("Configuration/evaluations.json"), isoDates: true)

        onProgress?(1.0, L10n.t(.splashEnvReady, lang: language))
        return root
    }

    // MARK: - Suppression complète des données démo

    public static func deleteDemoData() {
        let fm = FileManager.default
        if fm.fileExists(atPath: demoRootURL.path) {
            try? fm.removeItem(at: demoRootURL)
        }
        isDemoModeSaved = false
    }

    // MARK: - 138 Élèves (personnalités historiques décédées, 100 % libres de droits)

    private struct SeedPerson {
        let name: String // Format NOM Prénom
        let gender: Student.Gender
    }

    private static func buildDemoStudents(language: AppSettings.AppLanguage) -> [Student] {
        let classes: [(String, [SeedPerson])] = [
            ("4e1", [ // 26 Physiciens & Inventeurs
                SeedPerson(name: "CURIE Marie", gender: .female),
                SeedPerson(name: "EINSTEIN Albert", gender: .male),
                SeedPerson(name: "NEWTON Isaac", gender: .male),
                SeedPerson(name: "TESLA Nikola", gender: .male),
                SeedPerson(name: "EDISON Thomas", gender: .male),
                SeedPerson(name: "FRANKLIN Rosalind", gender: .female),
                SeedPerson(name: "GALILEI Galileo", gender: .male),
                SeedPerson(name: "FARADAY Michael", gender: .male),
                SeedPerson(name: "MAXWELL James Clerk", gender: .male),
                SeedPerson(name: "BELL Alexander Graham", gender: .male),
                SeedPerson(name: "PASTEUR Louis", gender: .male),
                SeedPerson(name: "GUTENBERG Johannes", gender: .male),
                SeedPerson(name: "WATT James", gender: .male),
                SeedPerson(name: "VOLTA Alessandro", gender: .male),
                SeedPerson(name: "AMPERE Andre-Marie", gender: .male),
                SeedPerson(name: "LAVOISIER Antoine", gender: .male),
                SeedPerson(name: "BECQUEREL Henri", gender: .male),
                SeedPerson(name: "MARCONI Guglielmo", gender: .male),
                SeedPerson(name: "BOHR Niels", gender: .male),
                SeedPerson(name: "PLANCK Max", gender: .male),
                SeedPerson(name: "SCHRODINGER Erwin", gender: .male),
                SeedPerson(name: "FEYNMAN Richard", gender: .male),
                SeedPerson(name: "MEITNER Lise", gender: .female),
                SeedPerson(name: "HOOKE Robert", gender: .male),
                SeedPerson(name: "FRANKLIN Benjamin", gender: .male),
                SeedPerson(name: "HEISENBERG Werner", gender: .male)
            ]),
            ("4e3", [ // 25 Mathématiciens & Pionniers de l'informatique
                SeedPerson(name: "LOVELACE Ada", gender: .female),
                SeedPerson(name: "TURING Alan", gender: .male),
                SeedPerson(name: "GAUSS Carl Friedrich", gender: .male),
                SeedPerson(name: "EULER Leonhard", gender: .male),
                SeedPerson(name: "GERMAIN Sophie", gender: .female),
                SeedPerson(name: "GALOIS Evariste", gender: .male),
                SeedPerson(name: "PASCAL Blaise", gender: .male),
                SeedPerson(name: "DESCARTES Rene", gender: .male),
                SeedPerson(name: "FERMAT Pierre de", gender: .male),
                SeedPerson(name: "NOETHER Emmy", gender: .female),
                SeedPerson(name: "RAMANUJAN Srinivasa", gender: .male),
                SeedPerson(name: "GODEL Kurt", gender: .male),
                SeedPerson(name: "RIEMANN Bernhard", gender: .male),
                SeedPerson(name: "POINCARE Henri", gender: .male),
                SeedPerson(name: "CAUCHY Augustin", gender: .male),
                SeedPerson(name: "DU CHATELET Emilie", gender: .female),
                SeedPerson(name: "JOHNSON Katherine", gender: .female),
                SeedPerson(name: "MIRZAKHANI Maryam", gender: .female),
                SeedPerson(name: "HOPPER Grace", gender: .female),
                SeedPerson(name: "FIBONACCI Leonardo", gender: .male),
                SeedPerson(name: "AL-KHWARIZMI Muhammad", gender: .male),
                SeedPerson(name: "HYPATIE Alexandrie", gender: .female),
                SeedPerson(name: "EUCLIDE Alexandrie", gender: .male),
                SeedPerson(name: "ARCHIMEDE Syracuse", gender: .male),
                SeedPerson(name: "PYTHAGORE Samos", gender: .male)
            ]),
            ("3e1", [ // 28 Écrivains & Auteurs
                SeedPerson(name: "HUGO Victor", gender: .male),
                SeedPerson(name: "VERNE Jules", gender: .male),
                SeedPerson(name: "SAND George", gender: .female),
                SeedPerson(name: "ZOLA Emile", gender: .male),
                SeedPerson(name: "CAMUS Albert", gender: .male),
                SeedPerson(name: "BEAUVOIR Simone de", gender: .female),
                SeedPerson(name: "PROUST Marcel", gender: .male),
                SeedPerson(name: "APOLLINAIRE Guillaume", gender: .male),
                SeedPerson(name: "RIMBAUD Arthur", gender: .male),
                SeedPerson(name: "BAUDELAIRE Charles", gender: .male),
                SeedPerson(name: "SHAKESPEARE William", gender: .male),
                SeedPerson(name: "AUSTEN Jane", gender: .female),
                SeedPerson(name: "SHELLEY Mary", gender: .female),
                SeedPerson(name: "DICKENS Charles", gender: .male),
                SeedPerson(name: "CHRISTIE Agatha", gender: .female),
                SeedPerson(name: "CERVANTES Miguel de", gender: .male),
                SeedPerson(name: "ALIGHIERI Dante", gender: .male),
                SeedPerson(name: "TOLSTOI Leon", gender: .male),
                SeedPerson(name: "DOSTOIEVSKI Fiodor", gender: .male),
                SeedPerson(name: "POE Edgar Allan", gender: .male),
                SeedPerson(name: "TWAIN Mark", gender: .male),
                SeedPerson(name: "KAFKA Franz", gender: .male),
                SeedPerson(name: "WOOLF Virginia", gender: .female),
                SeedPerson(name: "ZWEIG Stefan", gender: .male),
                SeedPerson(name: "DUMAS Alexandre", gender: .male),
                SeedPerson(name: "LA FONTAINE Jean de", gender: .male),
                SeedPerson(name: "COLETTE Sidonie", gender: .female),
                SeedPerson(name: "POQUELIN Jean-Baptiste", gender: .male)
            ]),
            ("3e2", [ // 27 Peintres & Artistes
                SeedPerson(name: "DA VINCI Leonardo", gender: .male),
                SeedPerson(name: "MONET Claude", gender: .male),
                SeedPerson(name: "VAN GOGH Vincent", gender: .male),
                SeedPerson(name: "PICASSO Pablo", gender: .male),
                SeedPerson(name: "KAHLO Frida", gender: .female),
                SeedPerson(name: "MORISOT Berthe", gender: .female),
                SeedPerson(name: "DEGAS Edgar", gender: .male),
                SeedPerson(name: "CEZANNE Paul", gender: .male),
                SeedPerson(name: "RENOIR Auguste", gender: .male),
                SeedPerson(name: "MATISSE Henri", gender: .male),
                SeedPerson(name: "DALI Salvador", gender: .male),
                SeedPerson(name: "MAGRITTE Rene", gender: .male),
                SeedPerson(name: "REMBRANDT van Rijn", gender: .male),
                SeedPerson(name: "VERMEER Johannes", gender: .male),
                SeedPerson(name: "BOTTICELLI Sandro", gender: .male),
                SeedPerson(name: "SANZIO Raphael", gender: .male),
                SeedPerson(name: "VELASQUEZ Diego", gender: .male),
                SeedPerson(name: "GOYA Francisco de", gender: .male),
                SeedPerson(name: "MANET Edouard", gender: .male),
                SeedPerson(name: "PISSARRO Camille", gender: .male),
                SeedPerson(name: "KLIMT Gustav", gender: .male),
                SeedPerson(name: "MUNCH Edvard", gender: .male),
                SeedPerson(name: "HOKUSAI Katsushika", gender: .male),
                SeedPerson(name: "BONHEUR Rosa", gender: .female),
                SeedPerson(name: "GENTILESCHI Artemisia", gender: .female),
                SeedPerson(name: "BUONARROTI Michel-Ange", gender: .male),
                SeedPerson(name: "CARAVAGE Michelangelo", gender: .male)
            ]),
            ("3e5", [ // 32 Présidents, Figures historiques & Explorateurs
                SeedPerson(name: "LINCOLN Abraham", gender: .male),
                SeedPerson(name: "WASHINGTON George", gender: .male),
                SeedPerson(name: "JEFFERSON Thomas", gender: .male),
                SeedPerson(name: "ROOSEVELT Franklin", gender: .male),
                SeedPerson(name: "KENNEDY John", gender: .male),
                SeedPerson(name: "DE GAULLE Charles", gender: .male),
                SeedPerson(name: "POMPIDOU Georges", gender: .male),
                SeedPerson(name: "MITTERRAND Francois", gender: .male),
                SeedPerson(name: "MANDELA Nelson", gender: .male),
                SeedPerson(name: "VEIL Simone", gender: .female),
                SeedPerson(name: "CHURCHILL Winston", gender: .male),
                SeedPerson(name: "GANDHI Mahatma", gender: .male),
                SeedPerson(name: "KING Martin Luther", gender: .male),
                SeedPerson(name: "CLEMENCEAU Georges", gender: .male),
                SeedPerson(name: "JAURES Jean", gender: .male),
                SeedPerson(name: "BLUM Leon", gender: .male),
                SeedPerson(name: "SCHOELCHER Victor", gender: .male),
                SeedPerson(name: "BONAPARTE Napoleon", gender: .male),
                SeedPerson(name: "MOULIN Jean", gender: .male),
                SeedPerson(name: "BAKER Josephine", gender: .female),
                SeedPerson(name: "POLO Marco", gender: .male),
                SeedPerson(name: "COLOMB Christophe", gender: .male),
                SeedPerson(name: "MAGELLAN Fernand de", gender: .male),
                SeedPerson(name: "DE GAMA Vasco", gender: .male),
                SeedPerson(name: "COOK James", gender: .male),
                SeedPerson(name: "AMUNDSEN Roald", gender: .male),
                SeedPerson(name: "SHACKLETON Ernest", gender: .male),
                SeedPerson(name: "DAVID-NEEL Alexandra", gender: .female),
                SeedPerson(name: "EARHART Amelia", gender: .female),
                SeedPerson(name: "COUSTEAU Jacques-Yves", gender: .male),
                SeedPerson(name: "TAZIEFF Haroun", gender: .male),
                SeedPerson(name: "TUBMAN Harriet", gender: .female)
            ])
        ]

        var nextId = 1
        var usedLogins = Set<String>()
        var result: [Student] = []
        result.reserveCapacity(138)

        for (className, members) in classes {
            for person in members {
                var login = Student.generateLogin(from: person.name)
                if login.isEmpty { login = "eleve\(nextId)" }
                var uniqueLogin = login
                var suffix = 2
                while usedLogins.contains(uniqueLogin) {
                    uniqueLogin = "\(login)\(suffix)"
                    suffix += 1
                }
                usedLogins.insert(uniqueLogin)

                let password = PasswordGenerator.generatePassphrase(wordCount: 2, language: language)
                result.append(Student(
                    id: nextId,
                    name: person.name,
                    classe: className,
                    gender: person.gender,
                    login: uniqueLogin,
                    password: password,
                    urlDropbox: ""
                ))
                nextId += 1
            }
        }
        return result
    }

    // MARK: - Spécifications des 5 évaluations

    private enum SubjectKind {
        case physics, history, math, english, french
    }

    private struct DemoEvaluationSpec {
        let className: String
        let kind: SubjectKind
        let subject: String
        let title: String
        let fileName: String
        let duration: String
        let accentHex: String
        let progressRatio: Double
        let ex1Title: String
        let ex1Q1: String
        let ex1A1: String
        let ex1Q2: String
        let ex1A2: String
        let ex2Title: String
        let ex2Q: String
        let ex2A: String
        let ex3Title: String
        let ex3Prompt: String
        let ex3Q1: String
        let ex3A1: String
        let ex3Q2: String
        let ex3A2: String

        func initialAnnotatedPages(totalPages: Int) -> Int {
            guard progressRatio > 0 else { return 0 }
            if progressRatio >= 1.0 { return totalPages }
            return max(2, Int((Double(totalPages) * progressRatio).rounded()))
        }
    }

    private static func buildEvaluationSpecs(language: AppSettings.AppLanguage) -> [DemoEvaluationSpec] {
        // Les contenus de sujets sont réalistes et naturels (adaptés collège 4e/3e)
        [
            DemoEvaluationSpec(
                className: "4e1",
                kind: .physics,
                subject: "Physique-Chimie",
                title: "L'électricité et la loi d'Ohm",
                fileName: "4e1 - Physique-Chimie - Electricite et loi d'Ohm.pdf",
                duration: "45 min • Calculatrice autorisée",
                accentHex: "1D4ED8",
                progressRatio: 0.40,
                ex1Title: "Exercice 1 — Connaissances du cours  (6 pts)",
                ex1Q1: "1. Rappeler l'énoncé de la loi d'Ohm en précisant le nom et l'unité légale de chaque grandeur.",
                ex1A1: "La tension U (volts, V) aux bornes d'un dipôle ohmique est proportionnelle\nà l'intensité I (ampères, A) qui le traverse :  U = R × I,\noù R est la résistance exprimée en ohms (Ω).",
                ex1Q2: "2. Quel appareil mesure l'intensité du courant ? Comment le branche-t-on ?",
                ex1A2: "On utilise un ampèremètre branché en série dans le circuit.\nPour la tension, on utilise un voltmètre branché en dérivation.",
                ex2Title: "Exercice 2 — Application numérique  (6 pts)",
                ex2Q: "Une lampe fonctionne sous U = 12 V avec une intensité I = 250 mA.\nCalculer sa résistance équivalente R en détaillant la conversion.",
                ex2A: "Conversion : I = 250 mA = 0,25 A\nD'après la loi d'Ohm : U = R × I  donc  R = U / I\nR = 12 / 0,25 = 48 Ω\nLa résistance de la lampe est donc de 48 ohms.",
                ex3Title: "Exercice 3 — Schéma électrique et interprétation  (8 pts)",
                ex3Prompt: "Observer le circuit ci-dessous, puis répondre aux questions :",
                ex3Q1: "1. Calculer l'intensité I mesurée par l'ampèremètre A.",
                ex3A1: "I = U / R = 12 / 100 = 0,12 A (soit 120 mA).",
                ex3Q2: "2. Que se passe-t-il si l'on remplace R par une résistance de 200 Ω ?",
                ex3A2: "Plus la résistance est grande, plus elle s'oppose au passage du courant.\nL'intensité est donc divisée par 2 : elle vaut alors 0,06 A."
            ),
            DemoEvaluationSpec(
                className: "4e3",
                kind: .history,
                subject: "Histoire-Géographie",
                title: "La Révolution française et l'Empire",
                fileName: "4e3 - Histoire-Geo - Revolution francaise et Empire.pdf",
                duration: "50 min • Documents fournis",
                accentHex: "B45309",
                progressRatio: 0.0,
                ex1Title: "Exercice 1 — Repères chronologiques  (6 pts)",
                ex1Q1: "1. Citer deux événements majeurs de l'année 1789 et expliquer leur portée.",
                ex1A1: "La prise de la Bastille (14 juillet 1789) symbolise la fin de l'absolutisme.\nLa Déclaration des droits de l'homme et du citoyen (26 août) affirme\nl'égalité et les libertés fondamentales.",
                ex1Q2: "2. Quelle forme de régime est proclamée en septembre 1792 ?",
                ex1A2: "La Première République est proclamée le 21 septembre 1792,\nmettant fin à la monarchie constitutionnelle.",
                ex2Title: "Exercice 2 — Étude de texte  (6 pts)",
                ex2Q: "En quoi le Code civil de 1804 transforme-t-il durablement la société française ?",
                ex2A: "Le Code civil unifie les lois sur tout le territoire français et garantit\nl'égalité civile devant la loi ainsi que le droit de propriété.\nEn revanche, il maintient la femme sous l'autorité de son mari.",
                ex3Title: "Exercice 3 — Frise chronologique  (8 pts)",
                ex3Prompt: "Compléter l'analyse à partir de la frise ci-dessous :",
                ex3Q1: "1. Quelle période succède au Consulat en 1804 ?",
                ex3A1: "Le Premier Empire, avec le sacre de Napoléon Bonaparte en décembre 1804.",
                ex3Q2: "2. Expliquer brièvement comment les idées révolutionnaires diffusent en Europe.",
                ex3A2: "Les guerres napoléoniennes propagent le Code civil et remettent en cause\nles privilèges féodaux dans de nombreux États européens."
            ),
            DemoEvaluationSpec(
                className: "3e1",
                kind: .math,
                subject: "Mathématiques",
                title: "Théorème de Thalès et fonctions",
                fileName: "3e1 - Mathematiques - Theoreme de Thales et fonctions.pdf",
                duration: "55 min • Calculatrice autorisée",
                accentHex: "0F766E",
                progressRatio: 1.0,
                ex1Title: "Exercice 1 — Fonctions affines  (6 pts)",
                ex1Q1: "1. Soit f(x) = 3x - 5. Calculer l'image de 4 et l'antécédent de 7.",
                ex1A1: "f(4) = 3 × 4 - 5 = 12 - 5 = 7.\nL'antécédent de 7 vérifie 3x - 5 = 7, donc 3x = 12 et x = 4.",
                ex1Q2: "2. La fonction g(x) = -2x est-elle linéaire ? Justifier.",
                ex1A2: "Oui, car elle s'écrit sous la forme g(x) = ax avec a = -2.\nSa représentation graphique est une droite passant par l'origine.",
                ex2Title: "Exercice 2 — Problème de proportionnalité  (6 pts)",
                ex2Q: "Un forfait propose 12 € d'abonnement puis 0,15 € par SMS envoyé.\nExprimer le coût C(n) pour n SMS, puis calculer C(40).",
                ex2A: "C(n) = 0,15n + 12 (fonction affine).\nC(40) = 0,15 × 40 + 12 = 6 + 12 = 18 €.",
                ex3Title: "Exercice 3 — Théorème de Thalès  (8 pts)",
                ex3Prompt: "Dans le triangle ABC ci-dessous, (MN) // (BC), AM = 3 cm, AB = 5 cm et AC = 7,5 cm.",
                ex3Q1: "1. Calculer la longueur AN en citant les hypothèses du théorème.",
                ex3A1: "Les droites (MN) et (BC) sont parallèles et A, M, B ainsi que A, N, C sont alignés.\nD'après Thalès : AM/AB = AN/AC  soit  3/5 = AN/7,5  donc AN = 4,5 cm.",
                ex3Q2: "2. Si BC = 10 cm, en déduire la longueur MN.",
                ex3A2: "MN/BC = 3/5  donc  MN = 10 × 3 / 5 = 6 cm."
            ),
            DemoEvaluationSpec(
                className: "3e2",
                kind: .english,
                subject: "Anglais",
                title: "Environment & Future Challenges",
                fileName: "3e2 - Anglais - Environment & Future Challenges.pdf",
                duration: "45 min • No dictionary allowed",
                accentHex: "7C3AED",
                progressRatio: 0.65,
                ex1Title: "Part 1 — Reading Comprehension  (6 pts)",
                ex1Q1: "1. Why do young activists encourage schools to reduce single-use plastic?",
                ex1A1: "Because single-use plastic pollutes oceans and harms marine wildlife.\nReusable bottles and recycling bins help reduce waste every day.",
                ex1Q2: "2. Give two synonyms from the lesson for 'protect the environment'.",
                ex1A2: "We can say 'preserve nature' and 'save the planet' (or 'be eco-friendly').",
                ex2Title: "Part 2 — Grammar: Future & Obligation  (6 pts)",
                ex2Q: "Complete with 'must', 'should' or 'will':\nEvery citizen ... sort their waste. If we act now, cities ... become cleaner.",
                ex2A: "Every citizen must sort their waste.\nIf we act now, cities will become cleaner and greener in the future.\nWe should also use public transport or bicycles more often.",
                ex3Title: "Part 3 — Short Writing  (8 pts)",
                ex3Prompt: "Write 6 to 8 lines explaining how your school could become more sustainable.",
                ex3Q1: "Key ideas included in paragraph:",
                ex3A1: "Our school could install solar panels on the roof and save electricity.",
                ex3Q2: "Develop your conclusion with a clear opinion:",
                ex3A2: "In my opinion, small daily actions matter. If every student turns off the lights\nand brings a reusable bottle, we will make a real difference together."
            ),
            DemoEvaluationSpec(
                className: "3e5",
                kind: .french,
                subject: "Français",
                title: "Récit autobiographique et argumentation",
                fileName: "3e5 - Francais - Recit autobiographique et argumentation.pdf",
                duration: "55 min • Sujet de réflexion",
                accentHex: "BE185D",
                progressRatio: 0.0,
                ex1Title: "Partie 1 — Compréhension du texte  (6 pts)",
                ex1Q1: "1. Relever deux indices montrant que le narrateur raconte un souvenir d'enfance.",
                ex1A1: "On observe l'emploi du « je » et de l'imparfait (« je regardais », « nous allions »),\nainsi que des connecteurs temporels comme « à cette époque ».",
                ex1Q2: "2. Quelle émotion domine à la fin de l'extrait ? Justifier avec une citation.",
                ex1A2: "La nostalgie domine : le narrateur évoque avec tendresse la maison familiale\net le silence rassurant du jardin au crépuscule.",
                ex2Title: "Partie 2 — Langue et grammaire  (6 pts)",
                ex2Q: "Identifier la figure de style et expliquer son effet :\n« Les heures coulaient comme une rivière paisible entre les arbres. »",
                ex2A: "C'est une comparaison (outil : « comme ») qui associe le temps à une rivière.\nElle accentue la douceur et la fluidité du souvenir évoqué.",
                ex3Title: "Partie 3 — Paragraphe argumenté  (8 pts)",
                ex3Prompt: "Rédiger un paragraphe structuré : selon vous, l'écriture permet-elle de mieux se connaître ?",
                ex3Q1: "Idée directrice (thèse) :",
                ex3A1: "L'écriture autobiographique offre un recul précieux pour comprendre ses émotions.",
                ex3Q2: "Argument développé et exemple :",
                ex3A2: "En mettant des mots sur ses doutes et ses joies, l'auteur éclaire son passé\net donne du sens à ses choix, comme le montre le journal tenu par un adolescent."
            )
        ]
    }

    // MARK: - Rendu Vectoriel CoreGraphics / CoreText des PDF (2 pages par élève)

    private static let fontsRegisteredLock = NSLock()
    private nonisolated(unsafe) static var fontsRegistered = false

    private static func registerBundledFonts() {
        fontsRegisteredLock.lock()
        defer { fontsRegisteredLock.unlock() }
        guard !fontsRegistered else { return }
        fontsRegistered = true

        let names = ["HomemadeApple-Regular", "Caveat", "Kalam-Regular", "DancingScript", "PatrickHand-Regular"]
        for name in names {
            if let url = Bundle.main.url(forResource: name, withExtension: "ttf")
                ?? Bundle.main.url(forResource: name, withExtension: "ttf", subdirectory: "Fonts") {
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            }
        }
    }

    private static func renderEvaluationPDF(
        spec: DemoEvaluationSpec,
        students: [Student],
        to url: URL
    ) throws {
        var mediaBox = CGRect(x: 0, y: 0, width: 595, height: 842) // A4
        guard let consumer = CGDataConsumer(url: url as CFURL),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw NSError(domain: "DemoDataGenerator", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unable to create PDF context"])
        }

        let totalStudents = students.count
        let pageSize = mediaBox.size

        for (index, student) in students.enumerated() {
            // Page 1
            ctx.beginPDFPage(nil)
            ctx.saveGState()
            // Coordonnées top-down pour un dessin lisible et précis
            ctx.translateBy(x: 0, y: pageSize.height)
            ctx.scaleBy(x: 1, y: -1)
            drawPage1(ctx: ctx, size: pageSize, spec: spec, student: student, copyIndex: index + 1, totalCopies: totalStudents)
            ctx.restoreGState()
            ctx.endPDFPage()

            // Page 2
            ctx.beginPDFPage(nil)
            ctx.saveGState()
            ctx.translateBy(x: 0, y: pageSize.height)
            ctx.scaleBy(x: 1, y: -1)
            drawPage2(ctx: ctx, size: pageSize, spec: spec, student: student, copyIndex: index + 1, totalCopies: totalStudents)
            ctx.restoreGState()
            ctx.endPDFPage()
        }

        ctx.closePDF()
    }

    private static func cgColor(_ hex: String, alpha: CGFloat = 1.0) -> CGColor {
        let clean = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: clean).scanHexInt64(&int)
        let r = CGFloat((int >> 16) & 0xFF) / 255.0
        let g = CGFloat((int >> 8) & 0xFF) / 255.0
        let b = CGFloat(int & 0xFF) / 255.0
        return CGColor(red: r, green: g, blue: b, alpha: alpha)
    }

    private static func ctFont(_ name: String, size: CGFloat, bold: Bool = false) -> CTFont {
        if !name.isEmpty && name != "system" {
            let f = CTFontCreateWithName(name as CFString, size, nil)
            let actual = CTFontCopyPostScriptName(f) as String
            if actual.lowercased().contains(name.lowercased().prefix(5)) {
                return f
            }
        }
        return CTFontCreateUIFontForLanguage(bold ? .emphasizedSystem : .system, size, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
    }

    /// Dessine du texte dans un rectangle en coordonnées top-down (Y augmente vers le bas).
    private static func drawTopDownText(
        _ text: String,
        in rect: CGRect,
        ctx: CGContext,
        font: CTFont,
        colorHex: String,
        alignment: CTTextAlignment = .left,
        lineSpacing: CGFloat = 3
    ) {
        var align = alignment
        var spacing = lineSpacing
        let para: CTParagraphStyle = withUnsafePointer(to: &align) { alignPtr in
            withUnsafePointer(to: &spacing) { spacingPtr in
                let settings: [CTParagraphStyleSetting] = [
                    CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: alignPtr),
                    CTParagraphStyleSetting(spec: .lineSpacingAdjustment, valueSize: MemoryLayout<CGFloat>.size, value: spacingPtr)
                ]
                return CTParagraphStyleCreate(settings, settings.count)
            }
        }
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: cgColor(colorHex),
            kCTParagraphStyleAttributeName: para
        ]
        let attrStr = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary)!
        let framesetter = CTFramesetterCreateWithAttributedString(attrStr)

        ctx.saveGState()
        // Re-flip localement pour que CoreText dessine les glyphes à l'endroit
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        let localRect = CGRect(x: 0, y: 0, width: rect.width, height: rect.height)
        let path = CGPath(rect: localRect, transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRangeMake(0, 0), path, nil)
        CTFrameDraw(frame, ctx)
        ctx.restoreGState()
    }

    private static func drawRoundedRect(ctx: CGContext, rect: CGRect, radius: CGFloat, fillHex: String?, strokeHex: String? = nil, lineWidth: CGFloat = 1.0) {
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        if let f = fillHex {
            ctx.setFillColor(cgColor(f))
            ctx.addPath(path)
            ctx.fillPath()
        }
        if let s = strokeHex {
            ctx.setStrokeColor(cgColor(s))
            ctx.setLineWidth(lineWidth)
            ctx.addPath(path)
            ctx.strokePath()
        }
    }

    private static func drawLines(ctx: CGContext, x: CGFloat, startY: CGFloat, width: CGFloat, rows: Int, spacing: CGFloat) {
        ctx.setStrokeColor(cgColor("CBD5E1"))
        ctx.setLineWidth(0.75)
        for i in 0..<rows {
            let y = startY + CGFloat(i) * spacing
            ctx.move(to: CGPoint(x: x, y: y))
            ctx.addLine(to: CGPoint(x: x + width, y: y))
        }
        ctx.strokePath()
    }

    private static func drawPage1(
        ctx: CGContext,
        size: CGSize,
        spec: DemoEvaluationSpec,
        student: Student,
        copyIndex: Int,
        totalCopies: Int
    ) {
        let m: CGFloat = 42
        let w = size.width - m * 2

        ctx.setFillColor(cgColor("FFFFFF"))
        ctx.fill(CGRect(origin: .zero, size: size))

        // Bandeau en-tête établissement
        drawRoundedRect(ctx: ctx, rect: CGRect(x: m, y: 32, width: w, height: 74), radius: 6, fillHex: "F1F5F9", strokeHex: "94A3B8", lineWidth: 1.0)
        drawRoundedRect(ctx: ctx, rect: CGRect(x: m + 14, y: 44, width: 158, height: 22), radius: 5, fillHex: spec.accentHex)
        drawTopDownText("\(spec.subject.uppercased()) • \(spec.className)", in: CGRect(x: m + 14, y: 48, width: 158, height: 18), ctx: ctx, font: ctFont("system", size: 9, bold: true), colorHex: "FFFFFF", alignment: .center)
        drawTopDownText(spec.duration, in: CGRect(x: m + w - 210, y: 47, width: 196, height: 16), ctx: ctx, font: ctFont("system", size: 9), colorHex: "64748B", alignment: .right)
        drawTopDownText(spec.title, in: CGRect(x: m + 14, y: 73, width: w - 28, height: 26), ctx: ctx, font: ctFont("system", size: 17, bold: true), colorHex: "0F172A")

        // Cartouche élève + case note
        drawRoundedRect(ctx: ctx, rect: CGRect(x: m, y: 120, width: w - 116, height: 58), radius: 4, fillHex: "FFFFFF", strokeHex: "CBD5E1", lineWidth: 1.0)
        drawRoundedRect(ctx: ctx, rect: CGRect(x: m + w - 108, y: 120, width: 108, height: 58), radius: 4, fillHex: "FFFFFF", strokeHex: "CBD5E1", lineWidth: 1.0)

        drawTopDownText("NOM & PRÉNOM", in: CGRect(x: m + 12, y: 127, width: 160, height: 14), ctx: ctx, font: ctFont("system", size: 8, bold: true), colorHex: "64748B")
        drawTopDownText(student.name, in: CGRect(x: m + 12, y: 143, width: w - 210, height: 28), ctx: ctx, font: ctFont("PatrickHand-Regular", size: 20), colorHex: "1E3A8A")
        drawTopDownText("CLASSE", in: CGRect(x: m + w - 196, y: 127, width: 70, height: 14), ctx: ctx, font: ctFont("system", size: 8, bold: true), colorHex: "64748B")
        drawTopDownText(student.classe, in: CGRect(x: m + w - 196, y: 143, width: 70, height: 28), ctx: ctx, font: ctFont("PatrickHand-Regular", size: 20), colorHex: "1E3A8A")

        drawTopDownText("NOTE / 20", in: CGRect(x: m + w - 108, y: 127, width: 108, height: 14), ctx: ctx, font: ctFont("system", size: 8, bold: true), colorHex: "64748B", alignment: .center)
        if spec.progressRatio > 0 && copyIndex <= max(1, Int(Double(totalCopies) * spec.progressRatio)) {
            let grades = ["17,5 / 20", "15,0 / 20", "18,5 / 20", "14,0 / 20", "16,5 / 20", "19,0 / 20", "13,5 / 20"]
            let grade = grades[(copyIndex - 1) % grades.count]
            drawTopDownText(grade, in: CGRect(x: m + w - 108, y: 143, width: 108, height: 30), ctx: ctx, font: ctFont("Kalam-Regular", size: 21), colorHex: "DC2626", alignment: .center)
        }

        // Exercice 1
        drawTopDownText(spec.ex1Title, in: CGRect(x: m, y: 202, width: w, height: 22), ctx: ctx, font: ctFont("system", size: 12.5, bold: true), colorHex: "1E293B")
        ctx.setStrokeColor(cgColor(spec.accentHex))
        ctx.setLineWidth(1.6)
        ctx.move(to: CGPoint(x: m, y: 222))
        ctx.addLine(to: CGPoint(x: m + w, y: 222))
        ctx.strokePath()

        drawTopDownText(spec.ex1Q1, in: CGRect(x: m, y: 234, width: w, height: 36), ctx: ctx, font: ctFont("system", size: 10.5), colorHex: "334155")
        drawLines(ctx: ctx, x: m, startY: 294, width: w, rows: 3, spacing: 26)
        drawTopDownText(spec.ex1A1, in: CGRect(x: m + 8, y: 274, width: w - 16, height: 86), ctx: ctx, font: ctFont("PatrickHand-Regular", size: 13.5), colorHex: "1E3A8A", lineSpacing: 9)

        drawTopDownText(spec.ex1Q2, in: CGRect(x: m, y: 382, width: w, height: 30), ctx: ctx, font: ctFont("system", size: 10.5), colorHex: "334155")
        drawLines(ctx: ctx, x: m, startY: 434, width: w, rows: 2, spacing: 26)
        drawTopDownText(spec.ex1A2, in: CGRect(x: m + 8, y: 414, width: w - 16, height: 64), ctx: ctx, font: ctFont("PatrickHand-Regular", size: 13.5), colorHex: "1E3A8A", lineSpacing: 9)

        // Exercice 2
        drawTopDownText(spec.ex2Title, in: CGRect(x: m, y: 498, width: w, height: 22), ctx: ctx, font: ctFont("system", size: 12.5, bold: true), colorHex: "1E293B")
        ctx.setStrokeColor(cgColor(spec.accentHex))
        ctx.setLineWidth(1.6)
        ctx.move(to: CGPoint(x: m, y: 518))
        ctx.addLine(to: CGPoint(x: m + w, y: 518))
        ctx.strokePath()

        drawTopDownText(spec.ex2Q, in: CGRect(x: m, y: 530, width: w, height: 48), ctx: ctx, font: ctFont("system", size: 10.5), colorHex: "334155")
        drawLines(ctx: ctx, x: m, startY: 604, width: w, rows: 5, spacing: 26)
        drawTopDownText(spec.ex2A, in: CGRect(x: m + 8, y: 584, width: w - 16, height: 140), ctx: ctx, font: ctFont("PatrickHand-Regular", size: 14), colorHex: "1E3A8A", lineSpacing: 10)

        // Pied de page
        drawTopDownText("Page 1 / 2 — Copie \(copyIndex)/\(totalCopies) (\(student.name))", in: CGRect(x: m, y: size.height - 34, width: w, height: 16), ctx: ctx, font: ctFont("system", size: 8.5), colorHex: "94A3B8", alignment: .center)
    }

    private static func drawPage2(
        ctx: CGContext,
        size: CGSize,
        spec: DemoEvaluationSpec,
        student: Student,
        copyIndex: Int,
        totalCopies: Int
    ) {
        let m: CGFloat = 42
        let w = size.width - m * 2

        ctx.setFillColor(cgColor("FFFFFF"))
        ctx.fill(CGRect(origin: .zero, size: size))

        drawTopDownText("\(student.name) — \(spec.className)   •   \(spec.subject)", in: CGRect(x: m, y: 32, width: w, height: 18), ctx: ctx, font: ctFont("system", size: 9.5, bold: true), colorHex: "64748B")
        ctx.setStrokeColor(cgColor("CBD5E1"))
        ctx.setLineWidth(0.75)
        ctx.move(to: CGPoint(x: m, y: 52))
        ctx.addLine(to: CGPoint(x: m + w, y: 52))
        ctx.strokePath()

        drawTopDownText(spec.ex3Title, in: CGRect(x: m, y: 72, width: w, height: 22), ctx: ctx, font: ctFont("system", size: 12.5, bold: true), colorHex: "1E293B")
        ctx.setStrokeColor(cgColor(spec.accentHex))
        ctx.setLineWidth(1.6)
        ctx.move(to: CGPoint(x: m, y: 92))
        ctx.addLine(to: CGPoint(x: m + w, y: 92))
        ctx.strokePath()

        drawTopDownText(spec.ex3Prompt, in: CGRect(x: m, y: 104, width: w, height: 28), ctx: ctx, font: ctFont("system", size: 10.5), colorHex: "334155")

        // Schéma vectoriel spécifique à la matière
        let diagRect = CGRect(x: m + 42, y: 138, width: w - 84, height: 156)
        drawRoundedRect(ctx: ctx, rect: diagRect, radius: 6, fillHex: "F8FAFC", strokeHex: "CBD5E1", lineWidth: 1.0)
        drawSubjectDiagram(ctx: ctx, kind: spec.kind, rect: diagRect, accentHex: spec.accentHex)

        // Questions & réponses
        drawTopDownText(spec.ex3Q1, in: CGRect(x: m, y: 320, width: w, height: 24), ctx: ctx, font: ctFont("system", size: 10.5), colorHex: "334155")
        drawLines(ctx: ctx, x: m, startY: 368, width: w, rows: 3, spacing: 26)
        drawTopDownText(spec.ex3A1, in: CGRect(x: m + 8, y: 348, width: w - 16, height: 80), ctx: ctx, font: ctFont("PatrickHand-Regular", size: 14), colorHex: "1E3A8A", lineSpacing: 9)

        drawTopDownText(spec.ex3Q2, in: CGRect(x: m, y: 458, width: w, height: 28), ctx: ctx, font: ctFont("system", size: 10.5), colorHex: "334155")
        drawLines(ctx: ctx, x: m, startY: 510, width: w, rows: 5, spacing: 26)
        drawTopDownText(spec.ex3A2, in: CGRect(x: m + 8, y: 490, width: w - 16, height: 130), ctx: ctx, font: ctFont("PatrickHand-Regular", size: 13.5), colorHex: "1E3A8A", lineSpacing: 9)

        // Encadré appréciation professeur
        drawRoundedRect(ctx: ctx, rect: CGRect(x: m, y: 658, width: w, height: 118), radius: 6, fillHex: "F8FAFC", strokeHex: "CBD5E1", lineWidth: 1.0)
        drawTopDownText("APPRÉCIATION DU PROFESSEUR", in: CGRect(x: m + 14, y: 668, width: 240, height: 16), ctx: ctx, font: ctFont("system", size: 8.5, bold: true), colorHex: "64748B")

        drawTopDownText("Page 2 / 2 — Copie \(copyIndex)/\(totalCopies) (\(student.name))", in: CGRect(x: m, y: size.height - 34, width: w, height: 16), ctx: ctx, font: ctFont("system", size: 8.5), colorHex: "94A3B8", alignment: .center)
    }

    private static func drawSubjectDiagram(ctx: CGContext, kind: SubjectKind, rect: CGRect, accentHex: String) {
        ctx.saveGState()
        switch kind {
        case .physics:
            let lx = rect.minX + 76, rx = rect.maxX - 70
            let ty = rect.minY + 38, by = rect.maxY - 38
            ctx.setStrokeColor(cgColor("0F172A"))
            ctx.setLineWidth(2.0)
            ctx.stroke(CGRect(x: lx, y: ty, width: rx - lx, height: by - ty))
            // Pile
            ctx.setFillColor(cgColor("F8FAFC"))
            ctx.fill(CGRect(x: lx - 12, y: (ty + by)/2 - 12, width: 24, height: 24))
            ctx.move(to: CGPoint(x: lx - 14, y: (ty + by)/2 - 5))
            ctx.addLine(to: CGPoint(x: lx + 14, y: (ty + by)/2 - 5))
            ctx.strokePath()
            ctx.setLineWidth(3.6)
            ctx.move(to: CGPoint(x: lx - 7, y: (ty + by)/2 + 5))
            ctx.addLine(to: CGPoint(x: lx + 7, y: (ty + by)/2 + 5))
            ctx.strokePath()
            drawTopDownText("G (12 V)", in: CGRect(x: lx - 66, y: (ty + by)/2 - 7, width: 48, height: 16), ctx: ctx, font: ctFont("system", size: 9, bold: true), colorHex: "0F172A", alignment: .right)
            // Résistance
            let midX = (lx + rx) / 2
            drawRoundedRect(ctx: ctx, rect: CGRect(x: midX - 28, y: ty - 11, width: 56, height: 22), radius: 2, fillHex: "FFFFFF", strokeHex: "0F172A", lineWidth: 2.0)
            drawTopDownText("R = 100 Ω", in: CGRect(x: midX - 40, y: ty - 28, width: 80, height: 16), ctx: ctx, font: ctFont("system", size: 9, bold: true), colorHex: "0F172A", alignment: .center)
            // Ampèremètre
            let amp = CGRect(x: rx - 15, y: (ty + by)/2 - 15, width: 30, height: 30)
            ctx.setFillColor(cgColor("FFFFFF"))
            ctx.fillEllipse(in: amp)
            ctx.setStrokeColor(cgColor("0F172A"))
            ctx.setLineWidth(2.0)
            ctx.strokeEllipse(in: amp)
            drawTopDownText("A", in: CGRect(x: amp.minX, y: amp.minY + 7, width: 30, height: 18), ctx: ctx, font: ctFont("system", size: 12, bold: true), colorHex: "0F172A", alignment: .center)

        case .history:
            let y = rect.midY + 6
            ctx.setStrokeColor(cgColor(accentHex))
            ctx.setLineWidth(3.0)
            ctx.move(to: CGPoint(x: rect.minX + 34, y: y))
            ctx.addLine(to: CGPoint(x: rect.maxX - 34, y: y))
            ctx.strokePath()
            let events = [("1789", "Bastille & DDHC"), ("1792", "1re République"), ("1799", "Consulat"), ("1804", "1er Empire"), ("1815", "Waterloo")]
            let step = (rect.width - 108) / CGFloat(events.count - 1)
            for (i, ev) in events.enumerated() {
                let x = rect.minX + 54 + CGFloat(i) * step
                ctx.setFillColor(cgColor(accentHex))
                ctx.fillEllipse(in: CGRect(x: x - 6, y: y - 6, width: 12, height: 12))
                drawTopDownText(ev.0, in: CGRect(x: x - 28, y: y - 28, width: 56, height: 16), ctx: ctx, font: ctFont("system", size: 10, bold: true), colorHex: "0F172A", alignment: .center)
                drawTopDownText(ev.1, in: CGRect(x: x - 44, y: y + 14, width: 88, height: 28), ctx: ctx, font: ctFont("system", size: 8.5), colorHex: "475569", alignment: .center)
            }

        case .math:
            let A = CGPoint(x: rect.minX + 120, y: rect.minY + 26)
            let B = CGPoint(x: rect.minX + 60, y: rect.maxY - 24)
            let C = CGPoint(x: rect.maxX - 60, y: rect.maxY - 24)
            let M = CGPoint(x: A.x + (B.x - A.x) * 0.56, y: A.y + (B.y - A.y) * 0.56)
            let N = CGPoint(x: A.x + (C.x - A.x) * 0.56, y: A.y + (C.y - A.y) * 0.56)
            ctx.setStrokeColor(cgColor("0F172A"))
            ctx.setLineWidth(2.0)
            ctx.move(to: A); ctx.addLine(to: B); ctx.addLine(to: C); ctx.closePath(); ctx.strokePath()
            ctx.setStrokeColor(cgColor(accentHex))
            ctx.setLineWidth(2.2)
            ctx.move(to: M); ctx.addLine(to: N); ctx.strokePath()
            drawTopDownText("A", in: CGRect(x: A.x - 8, y: A.y - 18, width: 16, height: 14), ctx: ctx, font: ctFont("system", size: 10, bold: true), colorHex: "0F172A", alignment: .center)
            drawTopDownText("B", in: CGRect(x: B.x - 16, y: B.y - 4, width: 16, height: 14), ctx: ctx, font: ctFont("system", size: 10, bold: true), colorHex: "0F172A", alignment: .center)
            drawTopDownText("C", in: CGRect(x: C.x + 2, y: C.y - 4, width: 16, height: 14), ctx: ctx, font: ctFont("system", size: 10, bold: true), colorHex: "0F172A", alignment: .center)
            drawTopDownText("M", in: CGRect(x: M.x - 18, y: M.y - 10, width: 16, height: 14), ctx: ctx, font: ctFont("system", size: 10, bold: true), colorHex: accentHex, alignment: .center)
            drawTopDownText("N", in: CGRect(x: N.x + 4, y: N.y - 10, width: 16, height: 14), ctx: ctx, font: ctFont("system", size: 10, bold: true), colorHex: accentHex, alignment: .center)
            drawTopDownText("(MN) // (BC)", in: CGRect(x: rect.maxX - 125, y: rect.minY + 18, width: 108, height: 18), ctx: ctx, font: ctFont("system", size: 10, bold: true), colorHex: accentHex, alignment: .right)

        case .english:
            let cols = [("REDUCE", "Use less plastic\nTurn off lights"), ("REUSE", "Glass jars\nCloth bags"), ("RECYCLE", "Paper & cardboard\nMetal cans")]
            let cw = (rect.width - 56) / 3
            for (i, col) in cols.enumerated() {
                let cx = rect.minX + 16 + CGFloat(i) * (cw + 12)
                drawRoundedRect(ctx: ctx, rect: CGRect(x: cx, y: rect.minY + 26, width: cw, height: rect.height - 52), radius: 8, fillHex: "FFFFFF", strokeHex: accentHex, lineWidth: 1.4)
                drawTopDownText(col.0, in: CGRect(x: cx + 6, y: rect.minY + 42, width: cw - 12, height: 20), ctx: ctx, font: ctFont("system", size: 11, bold: true), colorHex: accentHex, alignment: .center)
                drawTopDownText(col.1, in: CGRect(x: cx + 6, y: rect.minY + 72, width: cw - 12, height: 50), ctx: ctx, font: ctFont("system", size: 9.5), colorHex: "334155", alignment: .center, lineSpacing: 6)
            }

        case .french:
            let steps = [("1. Thèse", "Idée défendue"), ("2. Argument", "Raison logique"), ("3. Exemple", "Œuvre / vécu")]
            let sw = (rect.width - 72) / 3
            for (i, step) in steps.enumerated() {
                let sx = rect.minX + 18 + CGFloat(i) * (sw + 18)
                drawRoundedRect(ctx: ctx, rect: CGRect(x: sx, y: rect.midY - 34, width: sw, height: 68), radius: 8, fillHex: "FFFFFF", strokeHex: accentHex, lineWidth: 1.5)
                drawTopDownText(step.0, in: CGRect(x: sx + 4, y: rect.midY - 20, width: sw - 8, height: 18), ctx: ctx, font: ctFont("system", size: 10.5, bold: true), colorHex: accentHex, alignment: .center)
                drawTopDownText(step.1, in: CGRect(x: sx + 4, y: rect.midY + 4, width: sw - 8, height: 18), ctx: ctx, font: ctFont("system", size: 9), colorHex: "475569", alignment: .center)
                if i < 2 {
                    drawTopDownText("→", in: CGRect(x: sx + sw, y: rect.midY - 12, width: 18, height: 22), ctx: ctx, font: ctFont("system", size: 14, bold: true), colorHex: accentHex, alignment: .center)
                }
            }
        }
        ctx.restoreGState()
    }

    // MARK: - Sidecar JSON d'annotations pré-placées (multilingue, tampons + stickers + textes manuscrits)

    private struct LocalizedStampTexts {
        let excellent: String
        let wellJustified: String
        let wellWritten: String
        let watchNuances: String
        let bravo: String
        let goodWork: String
        let specifyUnit: String
        let clearReasoning: String
    }

    private static func localizedStampTexts(for lang: AppSettings.AppLanguage) -> LocalizedStampTexts {
        let code: String = {
            if lang == .automatic {
                return Locale.preferredLanguages.first ?? "en"
            }
            return lang.rawValue
        }()
        if code.hasPrefix("fr") {
            return LocalizedStampTexts(
                excellent: "EXCELLENT !",
                wellJustified: "Bien justifié",
                wellWritten: "Bien écrit !",
                watchNuances: "Attention aux nuances",
                bravo: "Bravo !",
                goodWork: "Bon travail !",
                specifyUnit: "Préciser l'unité",
                clearReasoning: "Raisonnement clair et rigoureux."
            )
        } else if code.hasPrefix("es") {
            return LocalizedStampTexts(
                excellent: "¡EXCELENTE!",
                wellJustified: "Bien justificado",
                wellWritten: "¡Bien escrito!",
                watchNuances: "Cuidado con los matices",
                bravo: "¡Bravo!",
                goodWork: "¡Buen trabajo!",
                specifyUnit: "Indicar la unidad",
                clearReasoning: "Razonamiento claro y riguroso."
            )
        } else if code.hasPrefix("it") {
            return LocalizedStampTexts(
                excellent: "OTTIMO!",
                wellJustified: "Ben giustificato",
                wellWritten: "Ben scritto!",
                watchNuances: "Attenzione alle sfumature",
                bravo: "Bravo!",
                goodWork: "Ottimo lavoro!",
                specifyUnit: "Indicare l'unità",
                clearReasoning: "Ragionamento chiaro e rigoroso."
            )
        } else if code.hasPrefix("de") {
            return LocalizedStampTexts(
                excellent: "AUSGEZEICHNET!",
                wellJustified: "Gut begründet",
                wellWritten: "Gut geschrieben!",
                watchNuances: "Auf Nuancen achten",
                bravo: "Bravo!",
                goodWork: "Gute Arbeit!",
                specifyUnit: "Einheit angeben",
                clearReasoning: "Klare und präzise Argumentation."
            )
        } else {
            return LocalizedStampTexts(
                excellent: "EXCELLENT!",
                wellJustified: "Well justified",
                wellWritten: "Well written!",
                watchNuances: "Watch the nuances",
                bravo: "Great job!",
                goodWork: "Good work!",
                specifyUnit: "Specify the unit",
                clearReasoning: "Clear and rigorous reasoning."
            )
        }
    }

    private static func buildDemoSidecar(
        spec: DemoEvaluationSpec,
        students: [Student],
        annotatedPages: Int,
        language: AppSettings.AppLanguage
    ) -> ScanAnnotationSidecar {
        let t = localizedStampTexts(for: language)

        let stampExcellent = StampDefinition(id: "excellent", title: t.excellent, icon: "", bgHex: "FFFFFF", fgHex: "10B981", fontName: "MarkerFelt-Wide", fontSize: 15, textAlignment: .center, rotationDegrees: -4, borderStyle: .handFrame, isFavorite: true)
        let stampJustified = StampDefinition(id: "bien_justifie", title: t.wellJustified, icon: "", bgHex: "FFFFFF", fgHex: "2563EB", fontName: "Caveat-Regular", fontSize: 19, textAlignment: .center, rotationDegrees: -2, borderStyle: .underline)
        let stampWellWritten = StampDefinition(id: "demo_well_written", title: t.wellWritten, icon: "", bgHex: "FFFFFF", fgHex: "10B981", fontName: "HomemadeApple-Regular", fontSize: 14, textAlignment: .center, rotationDegrees: -3, borderStyle: StampBorderStyle.none)
        let stampNuances = StampDefinition(id: "demo_nuances", title: t.watchNuances, icon: "", bgHex: "FFFFFF", fgHex: "D97706", fontName: "Kalam-Regular", fontSize: 15, textAlignment: .center, rotationDegrees: 2, borderStyle: .highlight)
        let stampUnit = StampDefinition(id: "demo_unit", title: t.specifyUnit, icon: "", bgHex: "FFFFFF", fgHex: "8B5CF6", fontName: "BradleyHandITCTT-Bold", fontSize: 14, textAlignment: .center, rotationDegrees: -3, borderStyle: .handCircle)

        let stickerValide = StampDefinition(id: "sticker_valide", title: "Validé", stickerFileName: "sticker_valide.png", isBuiltInSticker: true)
        let stickerBravo = StampDefinition(id: "sticker_bravo", title: "Bravo !", stickerFileName: "sticker_bravo_star.png", isBuiltInSticker: true)

        var pages: [String: PageAnnotationPayload] = [:]

        for pageIdx in 0..<annotatedPages {
            let isPage1 = (pageIdx % 2 == 0)
            let variant = (pageIdx / 2) % 3

            if isPage1 {
                var stamps: [PlacedStampItem] = []
                var texts: [PlacedTextItem] = []

                switch variant {
                case 0:
                    stamps.append(PlacedStampItem(stamp: stampExcellent, xRatio: 0.78, yRatio: 0.23, scale: 1.0, rotationDegrees: -5))
                    stamps.append(PlacedStampItem(stamp: stampJustified, xRatio: 0.77, yRatio: 0.42, scale: 1.0, rotationDegrees: -2))
                    stamps.append(PlacedStampItem(stamp: stickerValide, xRatio: 0.84, yRatio: 0.72, scale: 0.85, rotationDegrees: 7))
                    texts.append(PlacedTextItem(text: t.bravo, fontSize: 14, colorHex: "DC2626", fontName: "HomemadeApple-Regular", xRatio: 0.66, yRatio: 0.82, rotationDegrees: -2))
                case 1:
                    stamps.append(PlacedStampItem(stamp: stampWellWritten, xRatio: 0.76, yRatio: 0.24, scale: 1.05, rotationDegrees: -3))
                    stamps.append(PlacedStampItem(stamp: stickerBravo, xRatio: 0.83, yRatio: 0.73, scale: 0.9, rotationDegrees: -6))
                default:
                    stamps.append(PlacedStampItem(stamp: stampJustified, xRatio: 0.76, yRatio: 0.24, scale: 1.0, rotationDegrees: -2))
                    texts.append(PlacedTextItem(text: t.goodWork, fontSize: 15, colorHex: "059669", fontName: "Caveat-Regular", xRatio: 0.72, yRatio: 0.79, rotationDegrees: -1))
                }

                pages[String(pageIdx)] = PageAnnotationPayload(stamps: stamps, texts: texts)
            } else {
                var stamps: [PlacedStampItem] = []
                var texts: [PlacedTextItem] = []

                if variant == 0 {
                    stamps.append(PlacedStampItem(stamp: stampUnit, xRatio: 0.79, yRatio: 0.47, scale: 0.95, rotationDegrees: -3))
                    stamps.append(PlacedStampItem(stamp: stampNuances, xRatio: 0.75, yRatio: 0.69, scale: 0.95, rotationDegrees: 2))
                    stamps.append(PlacedStampItem(stamp: stickerBravo, xRatio: 0.16, yRatio: 0.86, scale: 0.88, rotationDegrees: -7))
                    texts.append(PlacedTextItem(text: t.clearReasoning, fontSize: 13, colorHex: "059669", fontName: "HomemadeApple-Regular", xRatio: 0.56, yRatio: 0.85, rotationDegrees: 0))
                } else {
                    stamps.append(PlacedStampItem(stamp: stampNuances, xRatio: 0.75, yRatio: 0.68, scale: 0.95, rotationDegrees: 2))
                    stamps.append(PlacedStampItem(stamp: stickerValide, xRatio: 0.16, yRatio: 0.86, scale: 0.8, rotationDegrees: 4))
                }

                pages[String(pageIdx)] = PageAnnotationPayload(stamps: stamps, texts: texts)
            }
        }

        return ScanAnnotationSidecar(version: 1, lastModified: Date(), pages: pages)
    }

    // MARK: - Helper JSON

    private static func writeJSON<T: Encodable>(_ value: T, to url: URL, isoDates: Bool) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if isoDates {
            encoder.dateEncodingStrategy = .iso8601
        }
        let data = try encoder.encode(value)
        try data.write(to: url, options: .atomic)
    }
}
