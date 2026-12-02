import Foundation

/// Confere se o resultado do modelo continua sendo o mesmo texto.
///
/// O modelo local às vezes responde ao conteúdo em vez de trabalhá-lo — uma
/// frase com ordem ("Escreva um poema…") voltava como um poema — ou troca
/// termos por outros de sentido diferente. A conferência é deliberadamente
/// folgada: serve para pegar o resultado que virou outra coisa, não para
/// julgar o estilo de uma reescrita legítima.
public enum TextFidelity {
    public enum Verdict: Equatable, Sendable {
        case faithful
        /// O resultado se afastou do original. `reason` vai para a prévia.
        case drifted(reason: String)

        public var isFaithful: Bool { self == .faithful }
    }

    public static func check(
        output: String,
        input: String,
        action: CorrectionAction
    ) -> Verdict {
        guard let policy = Policy(action) else { return .faithful }

        let inputWords = words(in: input)
        let outputWords = words(in: output)
        guard !inputWords.isEmpty else { return .faithful }

        // Números são o que mais custa errar num texto jurídico: datas,
        // valores, prazos, artigos de lei. Nenhuma ação que preserva o
        // conteúdo pode perdê-los.
        let missing = missingNumbers(from: input, in: output)
        if !missing.isEmpty {
            let list = missing.prefix(3).joined(separator: ", ")
            return .drifted(reason: "Números do original sumiram do resultado (\(list)).")
        }

        // Um resultado muito mais longo que o original é sinal de que o modelo
        // acrescentou conteúdo — respondeu à pergunta, escreveu o que o texto
        // pedia. A folga absoluta protege frases curtíssimas.
        let ceiling = max(Double(input.count) * policy.maximumGrowth, Double(input.count + 60))
        if Double(output.count) > ceiling {
            return .drifted(reason: "O resultado ficou bem mais longo que o original.")
        }

        if let maximumEdit = policy.maximumWordEditRatio, inputWords.count >= 4 {
            // Na revisão, acentos e caixa não contam: "peticao" e "petição"
            // são a mesma palavra para esta conta. Sobra o que mudou de fato.
            let distance = TextChangeCounter.wordDistance(inputWords, outputWords)
            let ratio = Double(distance) / Double(max(inputWords.count, outputWords.count))
            if ratio > maximumEdit {
                return .drifted(reason: "A revisão mudou palavras demais; confira se o sentido foi mantido.")
            }
        }

        if let minimumRecall = policy.minimumKeywordRecall {
            let keywords = significantWords(inputWords)
            if keywords.count >= 2 {
                let stems = Set(outputWords.map(stem))
                let kept = keywords.filter { stems.contains(stem($0)) }.count
                if Double(kept) / Double(keywords.count) < minimumRecall {
                    return .drifted(reason: "O resultado usa poucas das palavras-chave do original; confira se o sentido foi mantido.")
                }
            }
        }

        return .faithful
    }

    /// Entre duas tentativas, a que preserva mais do original.
    public static func score(output: String, input: String) -> Double {
        let keywords = significantWords(words(in: input))
        guard !keywords.isEmpty else { return 1 }
        let stems = Set(words(in: output).map(stem))
        return Double(keywords.filter { stems.contains(stem($0)) }.count) / Double(keywords.count)
    }

    // MARK: - Limites por ação

    private struct Policy {
        let maximumGrowth: Double
        let maximumWordEditRatio: Double?
        let minimumKeywordRecall: Double?

        init?(_ action: CorrectionAction) {
            switch action {
            case .correct:
                maximumGrowth = 1.5
                maximumWordEditRatio = 0.45
                minimumKeywordRecall = 0.7
            case .rewrite:
                maximumGrowth = 2.0
                maximumWordEditRatio = nil
                minimumKeywordRecall = 0.4
            case .professional, .friendly:
                maximumGrowth = 2.5
                maximumWordEditRatio = nil
                minimumKeywordRecall = 0.3
            case .concise:
                maximumGrowth = 1.3
                maximumWordEditRatio = nil
                minimumKeywordRecall = 0.35
            case .formalize:
                maximumGrowth = 2.5
                maximumWordEditRatio = nil
                minimumKeywordRecall = 0.25
            case .simplify:
                // Trocar jargão por palavra comum é o objetivo: aqui só se
                // confere o tamanho e os números.
                maximumGrowth = 3.0
                maximumWordEditRatio = nil
                minimumKeywordRecall = nil
            case .summarize, .keyPoints, .list, .table, .custom, .markdown:
                return nil
            }
        }
    }

    // MARK: - Palavras

    /// Palavras em minúsculas e sem acento, sem pontuação.
    static func words(in text: String) -> [String] {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "pt_BR"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    /// Sequências de dígitos do texto: "15/03" dá 15 e 03.
    static func numbers(in text: String) -> Set<String> {
        Set(text.components(separatedBy: CharacterSet.decimalDigits.inverted).filter { !$0.isEmpty })
    }

    /// Números do original ausentes do resultado. A busca é feita nos dígitos
    /// do resultado emendados, para "R$ 1.500,00" e "R$ 1500,00" contarem como
    /// o mesmo valor.
    static func missingNumbers(from input: String, in output: String) -> [String] {
        let joined = output.filter(\.isNumber)
        let outputWords = Set(words(in: output))
        return numbers(in: input).filter { number in
            if joined.contains(number) { return false }
            // Números pequenos podem ir por extenso ("3" → "três") e o mês de
            // uma data pode ir pelo nome ("15/03" → "15 de março").
            let value = Int(number.drop(while: { $0 == "0" })) ?? 0
            if let spelled = spelledNumbers[value], !outputWords.isDisjoint(with: spelled) { return false }
            if (1...12).contains(value), outputWords.contains(months[value - 1]) { return false }
            return true
        }.sorted()
    }

    private static let spelledNumbers: [Int: Set<String>] = [
        0: ["zero"], 1: ["um", "uma", "primeiro", "primeira"], 2: ["dois", "duas", "segundo", "segunda"],
        3: ["tres", "terceiro", "terceira"], 4: ["quatro", "quarto", "quarta"], 5: ["cinco", "quinto", "quinta"],
        6: ["seis", "sexto", "sexta"], 7: ["sete", "setimo", "setima"], 8: ["oito", "oitavo", "oitava"],
        9: ["nove", "nono", "nona"], 10: ["dez", "decimo", "decima"], 11: ["onze"], 12: ["doze"],
        13: ["treze"], 14: ["catorze", "quatorze"], 15: ["quinze"], 16: ["dezesseis"], 17: ["dezessete"],
        18: ["dezoito"], 19: ["dezenove"], 20: ["vinte"], 30: ["trinta"], 60: ["sessenta"], 90: ["noventa"]
    ]

    private static let months = [
        "janeiro", "fevereiro", "marco", "abril", "maio", "junho",
        "julho", "agosto", "setembro", "outubro", "novembro", "dezembro"
    ]

    /// Palavras com conteúdo: cinco letras ou mais e fora da lista de
    /// palavras gramaticais.
    static func significantWords(_ words: [String]) -> [String] {
        var seen = Set<String>()
        return words.filter { word in
            guard word.count >= 5, !stopWords.contains(word), word.contains(where: \.isLetter) else { return false }
            return seen.insert(word).inserted
        }
    }

    /// Radical grosseiro: as quatro primeiras letras. Aceita flexões
    /// ("chama" ↔ "chame", "comprove" ↔ "comprovar") sem dicionário.
    static func stem(_ word: String) -> String {
        String(word.prefix(4))
    }

    private static let stopWords: Set<String> = [
        "sobre", "entre", "porque", "quando", "ainda", "tambem", "mesmo", "mesma",
        "nosso", "nossa", "nossos", "nossas", "dessa", "desse", "desta", "deste",
        "nessa", "nesse", "nesta", "neste", "aquele", "aquela", "aquilo", "outro",
        "outra", "outros", "outras", "todos", "todas", "muito", "muita", "muitos",
        "muitas", "pouco", "pouca", "apenas", "somente", "assim", "entao", "porem",
        "contudo", "todavia", "sendo", "estar", "estao", "estava", "seria", "foram",
        "sejam", "temos", "tenho", "havia", "possa", "poder", "pode", "podem",
        "qualquer", "cada", "favor", "gostaria", "preciso", "precisa"
    ]
}
