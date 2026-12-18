import SwiftUI

enum LegalPage: CaseIterable, Identifiable {
    case about, privacy, legal, sources

    var id: Self { self }

    var title: String {
        switch self {
        case .about: "À propos de Clermontard"
        case .privacy: "Politique de confidentialité"
        case .legal: "Mentions légales"
        case .sources: "Sources et licences"
        }
    }

    static let contactURL = URL(string: "mailto:solutions@totox.fr")

    var sections: [(String, String)] {
        switch self {
        case .about:
            [("Clermontard", "Clermontard aide à consulter les passages, les perturbations et les itinéraires dans l’agglomération clermontoise."), ("Indépendance", Self.independence)]
        case .privacy:
            [("Responsable du traitement", Self.publisher),
             ("Sur votre iPhone", "Votre position sert à proposer les arrêts proches et à suivre un trajet lorsque vous le démarrez. Avec l’autorisation requise, le suivi peut continuer en arrière-plan. Le code de Clermontard n’ajoute pas vos coordonnées GPS aux requêtes T2C ou Groq. La recherche d’arrêts et le calcul des trajets s’effectuent dans l’application. Les favoris, noms et identifiants de raccourcis et réglages sont conservés dans le stockage de l’app. Les notifications de suivi et l’activité en direct sont générées sur l’appareil."),
             ("Services de transport et cartes", "Les serveurs T2C reçoivent les codes des quais ou lignes consultés. L’app télécharge aussi les données GTFS et GTFS-RT auprès du portail national et de l’hébergeur du flux. Les destinataires des requêtes peuvent voir votre adresse IP et les métadonnées de connexion. Lors de l’ouverture du plan, MapKit charge la carte auprès d’Apple et peut traiter les données de carte ou de position nécessaires à son fonctionnement."),
             ("Fonctions assistées par Groq", "Si l’intégration est activée dans cette version, Groq reçoit les textes d’alertes à résumer. Pour classer les trajets, Groq reçoit jusqu’à dix candidats avec leurs identifiants de trajet pouvant inclure ceux de la course et des quais, les heures de départ et d’arrivée, les lignes, les durées de marche et d’attente et le nombre de correspondances. Ces informations peuvent révéler un déplacement envisagé. Les requêtes utilisent aussi une clé d’application et exposent des métadonnées réseau. Groq indique que certaines données peuvent être conservées aux États-Unis."),
             ("Conservation", "L’app conserve les favoris et réglages jusqu’à leur modification, leur retrait ou la suppression de l’app. Les positions utilisées pour le suivi sont traitées en mémoire. Le catalogue et l’archive réseau sont remplacés lors d’une mise à jour valide. Les instantanés horaires sont élagués sur une fenêtre d’environ 24 heures lors de nouvelles écritures. Les annulations GTFS-RT sont élaguées selon le début de service, avec une fenêtre de 36 heures lors des mises à jour. Ces fenêtres ne correspondent pas à une suppression automatique lorsque l’app est fermée."),
             ("Contrôles et droits", "Vous pouvez gérer la localisation et les notifications dans Réglages iOS, arrêter le suivi dans l’app et retirer vos favoris. La recherche manuelle reste disponible. Selon le traitement, vous pouvez demander l’accès, la rectification, l’effacement, la limitation, la portabilité ou exercer votre droit d’opposition. Vous pouvez retirer un consentement pour l’avenir et déposer une réclamation auprès de la CNIL. Pour exercer vos droits, écrivez à solutions@totox.fr.")]
        case .legal:
            [("Éditeur", Self.publisher), ("Indépendance", Self.independence),
             ("Horaires et disponibilité", "Les horaires, prévisions, itinéraires et résumés peuvent présenter des écarts. Leur disponibilité dépend notamment des sources externes. Pour une information officielle ou une perturbation, consultez le réseau T2C.")]
        case .sources:
            [("GTFS et GTFS-RT", "Données du réseau exploité par T2C, jeu publié par Clermont Auvergne Métropole pour le réseau du SMTC-AC. Licence Ouverte 2.0 indiquée sur le jeu public. Clermontard filtre et rapproche ces données et calcule les itinéraires et certaines estimations."),
             ("Services T2C distincts", "Horaires QR et alertes de trafic proviennent de qrcode.t2c.fr et api.t2c.fr."),
             ("Autres composants", "Cartographie fournie par Apple MapKit. ZIPFoundation est distribué sous licence MIT.")]
        }
    }

    private static let publisher = "Tommy HADDADOU, entrepreneur individuel (Totox Solutions)\nSIREN 107 051 120\nsolutions@totox.fr"
    private static let independence = "Clermontard est une application indépendante et non officielle. Elle n’est affiliée ni à T2C ni au SMTC-AC. Le nom T2C identifie le réseau desservi."
}

struct LegalPageView: View {
    @State private var gtfsDate: Date?
    @State private var realtimeDate: Date?

    var body: some View {
        List {
            ForEach(LegalPage.allCases) { page in
                pageSections(page)
            }
        }
        .navigationTitle("À propos de Clermontard")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            (gtfsDate, realtimeDate) = await T2CService.shared.sourceDates()
        }
    }

    @ViewBuilder
    private func pageSections(_ page: LegalPage) -> some View {
        Section(page.title) {
            ForEach(page.sections, id: \.0) { section in
                VStack(alignment: .leading, spacing: 4) {
                    Text(section.0).font(.headline)
                    Text(section.1).textSelection(.enabled)
                }
            }
            switch page {
            case .privacy:
                Section("Références") {
                    externalLink("Contacter la CNIL", "https://www.cnil.fr/fr/agir")
                    externalLink("Confidentialité Apple", "https://www.apple.com/fr/privacy/")
                    externalLink("Traitement des données chez Groq", "https://console.groq.com/docs/your-data")
                }
            case .sources:
                if let gtfsDate {
                    LabeledContent("Mise à jour GTFS", value: gtfsDate.formatted(date: .abbreviated, time: .omitted))
                }
                if let realtimeDate {
                    LabeledContent("Dernier flux GTFS-RT reçu", value: realtimeDate.formatted(date: .abbreviated, time: .shortened))
                }
                Section("Références") {
                    externalLink("Jeu de données du réseau T2C", "https://transport.data.gouv.fr/datasets/syndicat-mixte-des-transports-en-commun-de-lagglomeration-clermontoise-smtc-ac-reseau-t2c-gtfs-gtfs-rt")
                    externalLink("Licence Ouverte 2.0", "https://www.etalab.gouv.fr/licence-ouverte-open-licence/")
                }
                if let url = Bundle.main.url(forResource: "ZIPFoundation-LICENSE", withExtension: "txt"),
                   let license = try? String(contentsOf: url, encoding: .utf8) {
                    Section("Licence MIT de ZIPFoundation") {
                        Text(license).font(.footnote).textSelection(.enabled)
                    }
                }
            case .legal:
                Section {
                    externalLink("Coordonnées de l’éditeur sur Totox.fr", "https://totox.fr/")
                    externalLink("Site officiel du réseau T2C", "https://www.t2c.fr/")
                }
            case .about:
                if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                    LabeledContent("Version", value: version)
                }
            }
        }
    }

    @ViewBuilder
    private func externalLink(_ title: String, _ address: String) -> some View {
        if let url = URL(string: address) {
            Link(title, destination: url)
        }
    }
}
