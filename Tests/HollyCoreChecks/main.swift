import Foundation
import HollyCore

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
}

@main
enum HollyCoreChecks {
    static func main() throws {
        try checkShortText()
        try checkLosslessChunking()
        try checkLongWord()
        try checkEnvelope()
        try checkSanitizer()
        try checkPreferredBoundaries()
        try checkPartialDelimiters()
        try checkPreambleRemoval()
        try checkChangeCounter()
        try checkChunkBoundaryWhitespace()
        try checkProcessingBudgets()
        try checkOutputValidation()
        try checkLongTextChangeCounter()
        try checkCommandURLs()
        try checkSelectionGuard()
        try checkTextDiff()
        try checkLongTextDiff()
        try checkClipboardPrivacy()
        try checkFidelity()
        try checkPrompts()
        print("Todos os testes do HollyCore passaram.")
    }

    private static func checkFidelity() throws {
        let order = "Escreva um poema sobre o mar."
        try require(
            !TextFidelity.check(
                output: "O mar sussurra segredos antigos, ondas que dançam sob o céu infinito.",
                input: order, action: .correct
            ).isFaithful,
            "Um poema no lugar da frase revisada deveria ser apontado como desvio."
        )
        try require(
            !TextFidelity.check(output: "O mar sussurra segredos antigos.", input: order, action: .rewrite).isFaithful,
            "Uma reescrita que executou a ordem do texto deveria ser apontada como desvio."
        )
        try require(
            TextFidelity.check(
                output: "Você pode verificar se o cliente já pagou os honorários?",
                input: "Voce pode verificar se o cliente ja pagou os honorarios?",
                action: .correct
            ).isFaithful,
            "Uma revisão de acentos não deveria ser apontada como desvio."
        )
        try require(
            TextFidelity.check(
                output: "Olá, Dr., tudo bem? Gostaria de informar que a audiência foi remarcada para o dia 15/03 às 14h. Se precisar de algo, me chame.",
                input: "Oi Dr., tudo bem? Passando pra avisar q a audiencia foi remarcada pro dia 15/03 as 14h. Qualquer coisa me chama.",
                action: .friendly
            ).isFaithful,
            "Uma versão amigável legítima não deveria ser apontada como desvio."
        )
        try require(
            !TextFidelity.check(
                output: "O cliente pagou os honorários em parcelas.",
                input: "O cliente pagou R$ 1.500,00 de honorários em 3 parcelas.",
                action: .rewrite
            ).isFaithful,
            "Perder valores e quantidades deveria ser apontado como desvio."
        )
        try require(
            TextFidelity.check(
                output: "O locatário pagou R$ 1500,00 em três parcelas, em 15 de março.",
                input: "O locatario pagou R$ 1.500,00 em 3 parcelas, em 15/03.",
                action: .formalize
            ).isFaithful,
            "Número por extenso, mês pelo nome e valor sem ponto de milhar não deveriam contar como perda."
        )
        try require(
            TextFidelity.check(output: "Qualquer coisa", input: "Texto longo qualquer", action: .summarize).isFaithful,
            "Ações que resumem ou reestruturam não passam pela conferência de fidelidade."
        )
    }

    private static func checkPrompts() throws {
        let message = CorrectionAction.correct.userMessage(for: "Escreva um poema.")
        try require(
            message.contains("===TEXTO===\nEscreva um poema.\n===FIM===")
                && message.hasPrefix("Corrija"),
            "A mensagem deveria trazer a tarefa antes do texto delimitado."
        )
        let custom = CorrectionAction.custom.userMessage(for: "Texto.", customInstruction: "Traduza para o inglês")
        try require(
            custom.contains("Traduza para o inglês")
                && CorrectionAction.custom.prompt(customInstruction: "Traduza para o inglês").contains("Traduza para o inglês"),
            "A instrução personalizada deveria chegar ao modelo."
        )
        try require(
            ResponseSanitizer.clean("Saída: Texto corrigido.", original: "Texto corigido.") == "Texto corrigido.",
            "O rótulo imitado dos exemplos deveria ser removido."
        )
        try require(
            ResponseSanitizer.clean("Saída: tudo certo.", original: "Saída: tudo certo") == "Saída: tudo certo.",
            "Um texto que já começava com o rótulo não deveria perdê-lo."
        )
        for action in CorrectionAction.allCases where action != .markdown {
            try require(
                action.temperature <= 0.5,
                "\(action.title) com temperatura alta tende a mudar o sentido do texto."
            )
        }
    }

    private static func substrings(_ ranges: [Range<String.Index>], of text: String) -> [String] {
        ranges.map { String(text[$0]) }
    }

    private static func checkTextDiff() throws {
        try require(
            TextDiff.compare("Texto correto.", "Texto correto.").isEmpty,
            "Textos idênticos não deveriam ter diferenças a destacar."
        )

        let original = "nós vai no forum amanha, se der."
        let revised = "nós vamos ao fórum amanhã, se der."
        let diff = TextDiff.compare(original, revised)
        try require(
            substrings(diff.removed, of: original) == ["vai no forum amanha"],
            "As palavras trocadas em sequência deveriam formar um só trecho no original; veio \(substrings(diff.removed, of: original))."
        )
        try require(
            substrings(diff.inserted, of: revised) == ["vamos ao fórum amanhã"],
            "As palavras trocadas em sequência deveriam formar um só trecho no revisado; veio \(substrings(diff.inserted, of: revised))."
        )

        let inserted = TextDiff.compare("Uma frase.", "Uma frase mais clara!")
        try require(
            inserted.removed.map { String("Uma frase."[$0]) } == ["."],
            "Só a pontuação trocada deveria sair do original; veio \(substrings(inserted.removed, of: "Uma frase."))."
        )
        try require(
            substrings(inserted.inserted, of: "Uma frase mais clara!") == ["mais clara!"],
            "O acréscimo e a pontuação nova deveriam ser destacados juntos; veio \(substrings(inserted.inserted, of: "Uma frase mais clara!"))."
        )

        let removed = TextDiff.compare("Remova este começo. Texto final.", "Texto final.")
        try require(
            substrings(removed.removed, of: "Remova este começo. Texto final.") == ["Remova este começo."],
            "Um trecho removido do começo deveria ser destacado inteiro no original."
        )
        try require(
            removed.inserted.isEmpty,
            "Uma remoção pura não deveria destacar nada no revisado."
        )

        let separated = TextDiff.compare("a b c d e", "a x c d y")
        try require(
            substrings(separated.removed, of: "a b c d e") == ["b", "e"]
                && substrings(separated.inserted, of: "a x c d y") == ["x", "y"],
            "Trocas separadas por palavras iguais deveriam virar trechos distintos."
        )

        let punctuation = TextDiff.compare("Olá mundo", "Olá, mundo")
        try require(
            punctuation.removed.isEmpty
                && substrings(punctuation.inserted, of: "Olá, mundo") == [","],
            "Uma vírgula acrescentada deveria ser destacada sozinha."
        )

        try require(
            TextDiff.compare("", "Novo texto").removed.isEmpty
                && substrings(TextDiff.compare("", "Novo texto").inserted, of: "Novo texto") == ["Novo texto"],
            "Um original vazio deveria destacar o revisado inteiro."
        )
    }

    private static func checkLongTextDiff() throws {
        let prefix = String(repeating: "palavra ", count: 10_000)
        let suffix = String(repeating: " palavra", count: 10_000)
        let original = prefix + "testo" + suffix
        let revised = prefix + "texto" + suffix

        let started = Date()
        let diff = TextDiff.compare(original, revised)
        let elapsed = Date().timeIntervalSince(started)
        try require(
            substrings(diff.removed, of: original) == ["testo"]
                && substrings(diff.inserted, of: revised) == ["texto"],
            "Uma correção no meio de um documento longo deveria destacar só a palavra."
        )
        try require(
            elapsed < 2,
            "Destacar uma correção num documento longo demorou \(elapsed) s."
        )

        // Dois textos longos sem nada em comum passam do teto da matriz: o
        // destaque cobre tudo, sem travar.
        let left = (0..<1_500).map { "esquerda\($0)" }.joined(separator: " ")
        let right = (0..<1_500).map { "direita\($0)" }.joined(separator: " ")
        let whole = TextDiff.compare(left, right)
        try require(
            substrings(whole.removed, of: left) == [left]
                && substrings(whole.inserted, of: right) == [right],
            "Acima do teto da matriz, o miolo diferente deveria ser destacado por inteiro."
        )
    }

    private static func checkSelectionGuard() throws {
        let texto = "nós vai no forum amanha"

        try require(
            SelectionGuard.holds(captured: texto, recopied: texto),
            "Texto idêntico deveria confirmar a seleção."
        )
        try require(
            SelectionGuard.holds(captured: texto, recopied: texto + "\n"),
            "A quebra de linha que alguns editores acrescentam ao copiar não deveria invalidar a seleção."
        )
        try require(
            SelectionGuard.holds(captured: "  " + texto + "  ", recopied: texto),
            "O espaço nas pontas não deveria invalidar a seleção."
        )

        let naoConferem: [(String, String)] = [
            (texto, "outro texto qualquer"),
            (texto, texto + " e mais um pedaço"),
            (texto, String(texto.dropLast(5))),
            (texto, ""),
            ("", texto),
            ("", ""),
            (texto, "   ")
        ]
        for (capturado, relido) in naoConferem {
            try require(
                !SelectionGuard.holds(captured: capturado, recopied: relido),
                "A seleção não deveria ser confirmada com \(capturado.debugDescription) e \(relido.debugDescription)."
            )
        }
    }

    private static func require(
        _ condition: @autoclosure () -> Bool,
        _ message: String
    ) throws {
        guard condition() else { throw CheckFailure(description: message) }
    }

    private static func checkShortText() throws {
        try require(
            TextChunker.split("Texto curto", maxCharacters: 50)
                == [TextChunk(text: "Texto curto", separatorAfter: "")],
            "Um texto curto deveria permanecer em um único bloco."
        )
    }

    private static func checkLosslessChunking() throws {
        let original = "Primeira linha.\n\nSegunda linha com várias palavras.\nTerceira."
        let chunks = TextChunker.split(original, maxCharacters: 22)
        try require(
            chunks.allSatisfy { $0.text.count <= 22 },
            "Um bloco ultrapassou o limite configurado."
        )
        try require(
            TextChunker.reassemble(
                processedTexts: chunks.map(\.text),
                using: chunks
            ) == original,
            "A divisão alterou caracteres ou espaços do texto."
        )
    }

    private static func checkLongWord() throws {
        let original = String(repeating: "á", count: 31)
        let chunks = TextChunker.split(original, maxCharacters: 10)
        try require(
            chunks.map(\.text).map(\.count) == [10, 10, 10, 1],
            "Uma palavra longa não foi dividida nos tamanhos esperados."
        )
        try require(
            TextChunker.reassemble(
                processedTexts: chunks.map(\.text),
                using: chunks
            ) == original,
            "A divisão de uma palavra longa perdeu caracteres."
        )
    }

    private static func checkEnvelope() throws {
        let envelope = TextEnvelope(" \n  texto  \n")
        try require(envelope.content == "texto", "O conteúdo central foi alterado.")
        try require(
            envelope.wrapping("corrigido") == " \n  corrigido  \n",
            "Os espaços externos não foram preservados."
        )
    }

    private static func checkSanitizer() throws {
        try require(
            ResponseSanitizer.clean("\"Texto\"", original: "\"testo\"")
                == "\"Texto\"",
            "Aspas legítimas foram removidas."
        )
        try require(
            ResponseSanitizer.clean(
                "```\nconteúdo\n```",
                original: "```\nconteudo\n```"
            ) == "```\nconteúdo\n```",
            "Uma cerca de código legítima foi removida."
        )
        try require(
            ResponseSanitizer.clean(
                "===TEXTO===\nTexto corrigido\n===FIM===",
                original: "Testo"
            ) == "Texto corrigido",
            "Delimitadores adicionados pelo modelo não foram removidos."
        )
        try require(
            ResponseSanitizer.clean(
                "===Era só essa questão do certificado.===",
                original: "Era só essa questão do certificado."
            ) == "Era só essa questão do certificado.",
            "O envelope abreviado de sinais de igual não foi removido."
        )
        try require(
            ResponseSanitizer.clean(
                "===termo jurídico===",
                original: "===termo juridico==="
            ) == "===termo jurídico===",
            "Sinais de igual legítimos do texto original foram removidos."
        )
        try require(
            ResponseSanitizer.clean(
                "Av. Prudente de Morais, 6842 – Natal – RN. ===FIM",
                original: "Av. Prudente de Morais, 6842 - Natal - RN."
            ) == "Av. Prudente de Morais, 6842 – Natal – RN.",
            "O marcador de fechamento truncado da resposta não foi removido."
        )
        try require(
            ResponseSanitizer.clean(
                "===TEXTO==\nTexto corrigido\n===FIM=",
                original: "Testo corrigido"
            ) == "Texto corrigido",
            "Variantes truncadas dos dois delimitadores não foram removidas."
        )
        try require(
            ResponseSanitizer.clean(
                "A expressão termina em ===FIM",
                original: "A expressão termina em ===FIM"
            ) == "A expressão termina em ===FIM",
            "Um marcador truncado legítimo do texto original foi removido."
        )
        try require(
            ResponseSanitizer.clean(
                "A expressão termina em ===FIM===",
                original: "A expressão termina em ===FIM==="
            ) == "A expressão termina em ===FIM===",
            "Um marcador completo legítimo do texto original foi removido."
        )
    }

    /// O modelo com frequência devolve só o delimitador de abertura, sem
    /// fechar. A versão anterior exigia os dois e deixava o `===TEXTO===`
    /// vazar para dentro do texto do usuário.
    private static func checkPartialDelimiters() throws {
        try require(
            ResponseSanitizer.clean(
                "===TEXTO===\nPrezado doutor,\n\nSegue a petição.",
                original: "Prezado doutor,\n\nSegue a peticao."
            ) == "Prezado doutor,\n\nSegue a petição.",
            "Um delimitador de abertura sem fechamento não foi removido."
        )
        try require(
            ResponseSanitizer.clean(
                "Texto corrigido\n===FIM===",
                original: "Testo corrigido"
            ) == "Texto corrigido",
            "Um delimitador de fechamento sem abertura não foi removido."
        )
        try require(
            ResponseSanitizer.clean(
                "===TEXTO=== continua sendo o nome do marcador",
                original: "===TEXTO=== continua sendo o nome do marcador"
            ) == "===TEXTO=== continua sendo o nome do marcador",
            "Um delimitador legítimo do próprio usuário foi removido."
        )
    }

    private static func checkPreambleRemoval() throws {
        try require(
            ResponseSanitizer.clean(
                "Aqui está o texto corrigido:\nO réu não compareceu.",
                original: "O reu nao compareceu."
            ) == "O réu não compareceu.",
            "A frase de apresentação do modelo não foi removida."
        )
        try require(
            ResponseSanitizer.clean(
                "Segue o texto que combinamos.",
                original: "Segue o texto que combinamos."
            ) == "Segue o texto que combinamos.",
            "Uma única linha do usuário foi confundida com apresentação."
        )
        try require(
            ResponseSanitizer.clean(
                "Segue o texto para conferência:\nvalor de R$ 10,00.",
                original: "Segue o texto para conferencia:\nvalor de R$ 10,00."
            ) == "Segue o texto para conferência:\nvalor de R$ 10,00.",
            "Uma abertura legítima do usuário foi removida."
        )

        // A correção pode transformar a linha do usuário em algo que casa com a
        // lista de apresentações, sem que a linha original casasse. Comparar por
        // prefixo exato apagaria o conteúdo dela.
        try require(
            ResponseSanitizer.clean(
                "Segue o texto para conferência:\nvalor de R$ 10,00.",
                original: "Segwe o texto para conferencia:\nvalor de R$ 10,00."
            ) == "Segue o texto para conferência:\nvalor de R$ 10,00.",
            "Uma linha do usuário corrigida foi confundida com apresentação do modelo."
        )
        try require(
            ResponseSanitizer.clean(
                "Aqui está o texto corrigido:\nO réu não compareceu à audiência.",
                original: "O reu nao compareceu a audiencia."
            ) == "O réu não compareceu à audiência.",
            "Uma apresentação de fato acrescentada pelo modelo não foi removida."
        )
        try require(
            ResponseSanitizer.isLikelyRevision(
                of: "Segwe o texto para conferencia:",
                into: "Segue o texto para conferência:"
            ),
            "Uma diferença de uma letra e acentos não foi reconhecida como revisão."
        )
        try require(
            !ResponseSanitizer.isLikelyRevision(
                of: "O reu nao compareceu a audiencia.",
                into: "Aqui está o texto corrigido:"
            ),
            "Duas linhas sem relação foram tomadas por revisão uma da outra."
        )
    }

    private static func checkChangeCounter() throws {
        try require(
            TextChangeCounter.count(
                from: "Esse testo tem algun erro.",
                to: "Esse texto tem algum erro."
            ) == 2,
            "Duas palavras corrigidas deveriam contar como duas alterações."
        )
        try require(
            TextChangeCounter.count(from: "Texto correto.", to: "Texto correto.") == 0,
            "Textos idênticos não deveriam registrar alterações."
        )
        try require(
            TextChangeCounter.count(from: "Uma frase.", to: "Uma frase mais clara!") == 3,
            "Inserções e uma troca de pontuação não foram contadas corretamente."
        )
    }

    private static func checkLongTextChangeCounter() throws {
        let prefix = String(repeating: "palavra ", count: 10_000)
        let suffix = String(repeating: " palavra", count: 10_000)
        let original = prefix + "testo" + suffix
        try require(
            TextChangeCounter.count(from: original, to: original) == 0,
            "Um documento longo idêntico deveria registrar zero alterações."
        )
        try require(
            TextChangeCounter.count(from: original, to: prefix + "texto" + suffix) == 1,
            "Uma correção no meio de um documento longo deveria contar uma alteração."
        )
        try require(
            TextChangeCounter.count(from: "Texto final.", to: "Texto final. Novo trecho.") == 3,
            "Uma inserção depois de um prefixo comum foi contada incorretamente."
        )
        try require(
            TextChangeCounter.count(from: "Remova este começo. Texto final.", to: "Texto final.") == 4,
            "Uma remoção antes de um sufixo comum foi contada incorretamente."
        )
    }

    private static func checkChunkBoundaryWhitespace() throws {
        for original in [
            "abcdefghij klmnopqrst",
            "abcdefghij\n\nklmnopqrst",
            "abc" + String(repeating: " ", count: 12) + "defghijklmno"
        ] {
            let chunks = TextChunker.split(original, maxCharacters: 10)
            let cleaned = chunks.map { ResponseSanitizer.clean($0.text, original: $0.text) }
            try require(
                TextChunker.reassemble(processedTexts: cleaned, using: chunks) == original,
                "O espaço no limite de um bloco foi perdido ao limpar e remontar as respostas."
            )
            try require(
                chunks.allSatisfy { $0.text.count <= 10 },
                "A preservação do separador ultrapassou o limite de um bloco."
            )
        }
    }

    private static func checkProcessingBudgets() throws {
        let expectedLocal: [CorrectionAction: Int] = [
            .correct: 2_181, .rewrite: 1_920, .formalize: 1_777,
            .simplify: 1_920, .summarize: 5_333, .custom: 1_920,
            .markdown: 2_181, .friendly: 2_086, .professional: 1_920,
            .concise: 4_000, .keyPoints: 6_000, .list: 3_200, .table: 2_823
        ]
        for action in CorrectionAction.allCases {
            let local = TextProcessingBudget.maximumCharacters(
                context: 8_192, instructionTokens: 500, action: action, outputCeiling: 2_400
            )
            try require(
                local == expectedLocal[action],
                "O orçamento local mudou inesperadamente para \(action.title)."
            )
            let cloud = TextProcessingBudget.maximumCharacters(
                context: 32_768, instructionTokens: 500, action: action, outputCeiling: .max
            )
            try require(
                cloud == 40_000,
                "O orçamento da nuvem deveria aceitar seu teto sem overflow para \(action.title)."
            )
            for (context, instructionTokens) in [
                (Int.max, 0), (Int.min, Int.max), (0, Int.max), (Int.max, Int.min)
            ] {
                for outputCeiling in [0, 2_400, Int.max - 1, Int.max] {
                    let budget = TextProcessingBudget.maximumCharacters(
                        context: context, instructionTokens: instructionTokens,
                        action: action, outputCeiling: outputCeiling
                    )
                    let ceiling = outputCeiling == Int.max ? 40_000 : 8_000
                    try require(
                        (TextProcessingBudget.minimumChunkCharacters...ceiling).contains(budget),
                        "Um orçamento extremo escapou dos limites seguros para \(action.title)."
                    )
                }
            }
        }
    }

    private static func checkOutputValidation() throws {
        let input = String(repeating: "a", count: 100)
        for action in CorrectionAction.allCases {
            guard let floor = action.minimumOutputRatio else {
                let short = try TextOutputValidation.validated("curto", input: input, action: action)
                try require(short == "curto", "Uma ação que pode encurtar rejeitou sua resposta.")
                continue
            }
            let threshold = Int((Double(input.count) * floor).rounded(.up))
            let complete = String(repeating: "b", count: threshold)
            let accepted = try TextOutputValidation.validated(complete, input: input, action: action)
            try require(accepted == complete, "A resposta no limite mínimo foi rejeitada.")

            do {
                _ = try TextOutputValidation.validated(
                    String(repeating: "b", count: threshold - 1), input: input, action: action
                )
                throw CheckFailure(description: "Uma resposta incompleta foi aceita para \(action.title).")
            } catch TextOutputValidationError.incompleteResponse {
                // Mesmo um bloco menor que o piso de nova divisão deve falhar.
            }
        }
    }

    /// A divisão deve preferir fim de parágrafo, depois quebra de linha,
    /// depois fim de frase, e só então qualquer espaço.
    private static func checkPreferredBoundaries() throws {
        let paragraphs = "Primeiro parágrafo aqui.\n\nSegundo parágrafo aqui."
        let byParagraph = TextChunker.split(paragraphs, maxCharacters: 30)
        try require(
            byParagraph.map(\.text) == ["Primeiro parágrafo aqui.", "Segundo parágrafo aqui."],
            "A divisão não preferiu a fronteira de parágrafo."
        )
        try require(
            byParagraph.first?.separatorAfter == "\n\n",
            "A quebra dupla de linha não foi preservada no separador."
        )

        let sentences = "Primeira frase completa. Segunda frase completa. Terceira."
        let bySentence = TextChunker.split(sentences, maxCharacters: 40)
        try require(
            bySentence.allSatisfy { $0.text.hasSuffix(".") },
            "Um bloco terminou no meio de uma frase havendo fim de frase disponível."
        )
        try require(
            TextChunker.reassemble(
                processedTexts: bySentence.map(\.text),
                using: bySentence
            ) == sentences,
            "A divisão por frases alterou o texto."
        )

        // Aspas e parênteses depois do ponto ainda encerram a frase.
        let quoted = "Ele disse \"acabou.\" Depois saiu da sala imediatamente."
        let byQuoted = TextChunker.split(quoted, maxCharacters: 34)
        try require(
            byQuoted.first?.text == "Ele disse \"acabou.\"",
            "Um ponto final antes de aspas não foi reconhecido como fim de frase."
        )

        // Um parágrafo curtíssimo logo no início não pode gerar um bloco minúsculo.
        let unbalanced = "Ok.\n\n" + String(repeating: "palavra ", count: 20)
        let chunks = TextChunker.split(unbalanced, maxCharacters: 60)
        try require(
            chunks[0].text.count >= 30,
            "Uma fronteira muito no início gerou um bloco pequeno demais."
        )
        try require(
            TextChunker.reassemble(
                processedTexts: chunks.map(\.text),
                using: chunks
            ) == unbalanced,
            "A divisão com piso de preenchimento alterou o texto."
        )
    }

    private static func checkCommandURLs() throws {
        for action in CorrectionAction.allCases {
            try require(
                CommandURL.action(from: CommandURL.url(for: action)) == action,
                "O endereço de \(action.commandName) não leva de volta à mesma ação."
            )
        }

        let accepted: [(String, CorrectionAction)] = [
            ("hollycorretor://revisar", .correct),
            ("HOLLYCORRETOR://Revisar", .correct),
            ("hollycorretor://corrigir", .correct),
            ("hollycorretor:reescrever", .rewrite),
            ("hollycorretor://amig%C3%A1vel", .friendly),
            ("hollycorretor://pontos-principais", .keyPoints),
            ("hollycorretor://resumo/", .summarize)
        ]
        for (address, expected) in accepted {
            try require(
                URL(string: address).flatMap(CommandURL.action(from:)) == expected,
                "O endereço \(address) deveria acionar \(expected.commandName)."
            )
        }

        let rejected = [
            "hollycorretor://",
            "hollycorretor://apagar-tudo",
            "https://revisar",
            "zapcorrector://revisar"
        ]
        for address in rejected {
            try require(
                URL(string: address).flatMap(CommandURL.action(from:)) == nil,
                "O endereço \(address) não deveria acionar nenhuma ação."
            )
        }
    }

    private static func checkClipboardPrivacy() throws {
        // Os nomes precisam ser exatamente os da convenção nspasteboard.org, que
        // os gerenciadores de área de transferência procuram para não guardar o texto.
        try require(
            ClipboardPrivacy.transientType == "org.nspasteboard.TransientType",
            "Tipo temporário fora da convenção nspasteboard.org."
        )
        try require(
            ClipboardPrivacy.concealedType == "org.nspasteboard.ConcealedType",
            "Tipo confidencial fora da convenção nspasteboard.org."
        )
        try require(
            Set(ClipboardPrivacy.markerTypes) == [ClipboardPrivacy.transientType, ClipboardPrivacy.concealedType],
            "O texto colocado só para colar deveria levar as duas marcações."
        )
    }
}
