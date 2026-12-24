import Foundation

let hudLanguage: String = {
    let raw = (ProcessInfo.processInfo.environment["FACEID_LANG"] ?? Locale.preferredLanguages.first ?? "en")
        .replacingOccurrences(of: "_", with: "-").lowercased()
    if raw.hasPrefix("pt-br") { return "pt-BR" }
    if raw.hasPrefix("zh-hans") || raw == "zh" || raw.hasPrefix("zh-cn") || raw.hasPrefix("zh-sg") { return "zh-Hans" }
    let base = String(raw.split(separator: "-").first ?? "en")
    return ["en", "fr", "es", "de", "it", "nl", "ja", "ko", "ru"].contains(base) ? base : "en"
}()
let hudTranslations: [String: [String: String]] = [
    "Use password": ["es": "Usar contraseña", "de": "Passwort verwenden", "it": "Usa password", "pt-BR": "Usar senha", "nl": "Gebruik wachtwoord", "ja": "パスワードを使用", "zh-Hans": "使用密码", "ko": "암호 사용", "ru": "Использовать пароль"],
    "Unlock with Mugshot": ["es": "Desbloquear con Mugshot", "de": "Mit Mugshot entsperren", "it": "Sblocca con Mugshot", "pt-BR": "Desbloquear com Mugshot", "nl": "Ontgrendel met Mugshot", "ja": "Mugshotでロック解除", "zh-Hans": "使用 Mugshot 解锁", "ko": "Mugshot으로 잠금 해제", "ru": "Разблокировать с Mugshot"],
    "Looking for your face": ["es": "Buscando tu rostro", "de": "Gesicht wird gesucht", "it": "Ricerca del volto", "pt-BR": "Procurando seu rosto", "nl": "Gezicht zoeken", "ja": "顔を探しています", "zh-Hans": "正在查找你的面孔", "ko": "얼굴을 찾는 중", "ru": "Поиск лица"],
    "Approve on your other Mac": ["es": "Aprueba en tu otro Mac", "de": "Auf dem anderen Mac bestätigen", "it": "Approva sull’altro Mac", "pt-BR": "Aprove no seu outro Mac", "nl": "Keur goed op je andere Mac", "ja": "もう一方のMacで承認してください", "zh-Hans": "请在另一台 Mac 上批准", "ko": "다른 Mac에서 승인하세요", "ru": "Подтвердите на другом Mac"],
    "Check other Mac": ["es": "Revisa el otro Mac", "de": "Anderen Mac prüfen", "it": "Controlla l’altro Mac", "pt-BR": "Verifique o outro Mac", "nl": "Controleer de andere Mac", "ja": "もう一方のMacを確認", "zh-Hans": "查看另一台 Mac", "ko": "다른 Mac 확인", "ru": "Проверьте другой Mac"],
    "Pattern matched": ["es": "Patrón reconocido", "de": "Muster erkannt", "it": "Sequenza riconosciuta", "pt-BR": "Padrão reconhecido", "nl": "Patroon herkend", "ja": "パターンが一致", "zh-Hans": "图案匹配", "ko": "패턴 일치", "ru": "Узор распознан"],
    "Enter your pattern": ["es": "Haz tu patrón", "de": "Muster eingeben", "it": "Inserisci la sequenza", "pt-BR": "Faça seu padrão", "nl": "Voer je patroon in", "ja": "パターンを入力", "zh-Hans": "输入你的图案", "ko": "패턴을 입력하세요", "ru": "Введите узор"],
    "Lift and try again": ["es": "Levanta los dedos y repite", "de": "Finger heben, erneut versuchen", "it": "Solleva le dita e riprova", "pt-BR": "Levante os dedos e repita", "nl": "Til op en probeer opnieuw", "ja": "指を離してもう一度", "zh-Hans": "抬起手指后重试", "ko": "손가락을 떼고 다시 하세요", "ru": "Поднимите пальцы и повторите"],
    "Face matched": ["es": "Rostro reconocido", "de": "Gesicht erkannt", "it": "Volto riconosciuto", "pt-BR": "Rosto reconhecido", "nl": "Gezicht herkend", "ja": "顔が一致しました", "zh-Hans": "面容匹配", "ko": "얼굴 일치", "ru": "Лицо распознано"],
    "Recognized": ["es": "Reconocido", "de": "Erkannt", "it": "Riconosciuto", "pt-BR": "Reconhecido", "nl": "Herkend", "ja": "認識しました", "zh-Hans": "已识别", "ko": "인식됨", "ru": "Распознано"],
    "Password": ["es": "Contraseña", "de": "Passwort", "it": "Password", "pt-BR": "Senha", "nl": "Wachtwoord", "ja": "パスワード", "zh-Hans": "密码", "ko": "암호", "ru": "Пароль"],
    "Scan failed": ["es": "Error al escanear", "de": "Scan fehlgeschlagen", "it": "Scansione non riuscita", "pt-BR": "Falha na leitura", "nl": "Scannen mislukt", "ja": "スキャン失敗", "zh-Hans": "扫描失败", "ko": "스캔 실패", "ru": "Ошибка сканирования"],
    "Use even lighting": ["es": "Usa luz uniforme", "de": "Gleichmäßig beleuchten", "it": "Usa luce uniforme", "pt-BR": "Use iluminação uniforme", "nl": "Zorg voor gelijkmatig licht", "ja": "均一な明るさにしてください", "zh-Hans": "请使用均匀的光线", "ko": "조명을 고르게 해주세요", "ru": "Обеспечьте ровное освещение"],
    "Turn your head slightly": ["es": "Gira un poco la cabeza", "de": "Kopf leicht drehen", "it": "Gira leggermente la testa", "pt-BR": "Vire um pouco a cabeça", "nl": "Draai uw hoofd iets", "ja": "顔を少し横に向けてください", "zh-Hans": "请稍微转头", "ko": "고개를 살짝 돌리세요", "ru": "Слегка поверните голову"],
    "Blink slowly": ["ko": "천천히 한 번 깜빡이세요", "ja": "ゆっくりまばたきしてください", "zh-Hans": "请缓慢眨眼一次", "de": "Langsam blinzeln", "es": "Parpadea despacio", "it": "Sbatti le palpebre lentamente", "pt-BR": "Pisque devagar", "nl": "Knipper langzaam", "ru": "Медленно моргните"],
    "Blink once": ["ko": "한 번 깜빡이세요", "ja": "一度まばたきしてください", "zh-Hans": "请眨眼一次", "de": "Einmal blinzeln", "es": "Parpadea una vez", "it": "Sbatti le palpebre", "pt-BR": "Pisque uma vez", "nl": "Knipper één keer", "ru": "Моргните один раз"],
    "Look at camera": ["es": "Mira a la cámara", "de": "In die Kamera sehen", "it": "Guarda la fotocamera", "pt-BR": "Olhe para a câmera", "nl": "Kijk naar de camera", "ja": "カメラを見てください", "zh-Hans": "请看向摄像头", "ko": "카메라를 바라보세요", "ru": "Посмотрите в камеру"],
    "No match": ["es": "Sin coincidencia", "de": "Keine Übereinstimmung", "it": "Nessuna corrispondenza", "pt-BR": "Sem correspondência", "nl": "Geen overeenkomst", "ja": "一致しません", "zh-Hans": "面容不匹配", "ko": "일치하지 않음", "ru": "Нет совпадения"],
    "Check gaze": ["es": "Revisa tu mirada", "de": "Blickrichtung prüfen", "it": "Controlla lo sguardo", "pt-BR": "Verifique o olhar", "nl": "Controleer je blik", "ja": "視線を確認", "zh-Hans": "请调整视线", "ko": "시선을 확인하세요", "ru": "Проверьте направление взгляда"],
    "Check lighting": ["es": "Revisa la iluminación", "de": "Beleuchtung prüfen", "it": "Controlla la luce", "pt-BR": "Verifique a iluminação", "nl": "Controleer de verlichting", "ja": "明るさを確認", "zh-Hans": "请检查光线", "ko": "조명을 확인하세요", "ru": "Проверьте освещение"]
]
private func T(_ en: String, _ fr: String) -> String {
    if hudLanguage == "fr" { return fr }
    return hudTranslations[en]?[hudLanguage] ?? en
}

enum HUDText {
    struct Lines: Equatable {
        let title: String
        let message: String
        var announcement: String { title + ". " + message }
    }

    static let states = ["scan", "success", "waiting", "failure", "mismatch", "attention", "dark",
                         "turn", "look", "blink", "light", "peer", "unlock"]
    static let contexts = ["generic", "app", "keychain", "system", "admin", "sudo", "token"]
    static let samples = ["generic": "Mugshot", "app": "“Safari” wants to unlock System Settings",
                          "keychain": "Keychain", "system": "Password", "admin": "Administrator",
                          "sudo": "sudo", "token": "Mugshot Face ID"]
    private static func fields(_ names: [String]) -> [String] {
        names.flatMap { ["notchText.\($0).title", "notchText.\($0).message"] }
    }
    static let keys = fields(states + contexts)
    static let legacyKeys = Set(fields(["scan", "success", "failure", "turn", "look", "blink", "light", "peer"]))
    static let additionalKeys = Set(keys).subtracting(legacyKeys)
    static func valid(_ labels: [String: String]?, keys: Set<String>, legacy: Bool = false) -> Bool {
        labels?.allSatisfy { key, value in
            keys.contains(key) && value.utf8.count <= 256 && bounded(value) == value &&
                (legacy || (!value.isEmpty && value.trimmingCharacters(in: .whitespacesAndNewlines) == value))
        } ?? true
    }
    static func restore(_ labels: [String: String]?, keys: Set<String>, to defaults: UserDefaults) {
        guard let labels else { return }
        // Compared as `read` gives them: a space just typed at the end is not a difference.
        let current = read(defaults)
        for key in keys where current[key] != labels[key] {
            defaults.set(labels[key], forKey: "faceid." + key)
        }
    }
    static func context(_ request: String) -> String {
        contexts.first { samples[$0] == request } ?? "app"
    }

    static func bounded(_ raw: String) -> String {
        var result = ""
        for character in raw.prefix(64) {
            let clean = character.isNewline ? " " : String(character.unicodeScalars.filter {
                !CharacterSet.controlCharacters.contains($0) && !(0x202A...0x202E).contains($0.value)
                    && !(0x2066...0x2069).contains($0.value)
            })
            guard result.utf8.count + clean.utf8.count <= 256 else { break }
            result += clean
        }
        return result
    }

    static func read(_ defaults: UserDefaults?) -> [String: String] {
        var result = [String: String]()
        for key in keys {
            if let raw = defaults?.string(forKey: "faceid." + key) {
                let value = bounded(raw).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { result[key] = value }
            }
        }
        return result
    }

    static func defaults(_ state: String, request: String) -> Lines {
        let title = request == "Mugshot" ? "Face ID" : request
        let message: String
        switch state {
        case "unlock": return Lines(title: T("Unlock with Mugshot", "Déverrouiller avec Mugshot"),
                                    message: T("Use password", "Utiliser le mot de passe"))
        case "success", "waiting":
            return Lines(title: T("Recognized", "Reconnu"), message: state == "waiting"
                ? T("Check other Mac", "Vérifiez l’autre Mac") : T("Face matched", "Visage reconnu"))
        case "failure", "mismatch", "attention", "dark":
            switch state {
            case "mismatch": message = T("No match", "Visage inconnu")
            case "attention": message = T("Check gaze", "Vérifiez le regard")
            case "dark": message = T("Check lighting", "Vérifiez la lumière")
            default: message = T("Scan failed", "Échec du scan")
            }
            return Lines(title: T("Password", "Mot de passe"), message: message)
        // Patterns (Beta): no custom texts, so not among the editable states.
        case "shapeSuccess": return Lines(title: T("Recognized", "Reconnu"), message: T("Pattern matched", "Motif reconnu"))
        case "shape": message = T("Enter your pattern", "Faites votre motif")
        case "shapeWrong": message = T("Lift and try again", "Levez les doigts et réessayez")
        case "turn": message = T("Turn your head slightly", "Tournez un peu la tête")
        case "look": message = T("Look at camera", "Regardez la caméra")
        case "blink": message = T("Blink once", "Clignez des yeux")
        case "blinkSlow": message = T("Blink slowly", "Clignez lentement des yeux")
        case "light": message = T("Use even lighting", "Éclairage uniforme")
        case "peer": message = T("Approve on your other Mac", "Approuvez sur votre autre Mac")
        default: message = T("Looking for your face", "Recherche du visage")
        }
        return Lines(title: title, message: message)
    }

    static func resolve(_ state: String, request: String, values: [String: String]) -> Lines {
        let base = defaults(state, request: request)
        let source = context(request)
        func field(_ name: String, _ fallback: String) -> String {
            var order = [state]
            switch state {
            case "scan": order.insert(source, at: 0)
            case "blinkSlow": if name == "title" { order += ["blink", source, "scan"] }
            case "turn", "look", "blink", "light", "peer": if name == "title" { order += [source, "scan"] }
            case "mismatch", "attention", "dark": order.append("failure")
            case "waiting": if name == "title" { order.append("success") }
            default: break
            }
            for key in order {
                if let text = values["notchText." + key + "." + name]?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !text.isEmpty { return text }
            }
            return fallback
        }
        return Lines(title: field("title", base.title), message: field("message", base.message))
    }
}
