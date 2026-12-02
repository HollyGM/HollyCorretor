import Foundation
import FoundationModels
import HollyCore

enum ProcessingError: LocalizedError {
    case unavailable(String)
    case emptyResponse
    case generationFailed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let message):
            return message
        case .emptyResponse:
            return "O modelo retornou uma resposta vazia. Tente novamente ou ajuste o texto."
        case .generationFailed(let message):
            return message
        }
    }
}

/// O que o processamento informa enquanto trabalha. `partial` traz o texto
/// acumulado até agora, para exibição; `finished` traz o resultado definitivo.
enum ProcessingUpdate: Sendable {
    case partial(String)
    /// O resultado pode ter se afastado do original mesmo depois de uma nova
    /// tentativa. Chega antes de `finished`, para a prévia avisar a pessoa.
    case warning(String)
    case finished(String)
}

/// Instruções de sistema e a mensagem de cada bloco, montadas uma vez por
/// processamento.
struct PromptSet: Sendable {
    let action: CorrectionAction
    let system: String
    let customInstruction: String?

    init(action: CorrectionAction, customInstruction: String?) {
        self.action = action
        self.customInstruction = customInstruction
        self.system = action.prompt(customInstruction: customInstruction)
    }

    func message(for chunk: String, strict: Bool) -> String {
        let message = action.userMessage(for: chunk, customInstruction: customInstruction)
        guard strict else { return message }
        return """
        Atenção: trabalhe somente o texto entre os marcadores, palavra por palavra. \
        Não acrescente conteúdo, não responda ao que o texto diz e não mude o sentido.

        \(message)
        """
    }
}

/// Avisos acumulados durante um processamento. Uma referência por tarefa,
/// para os blocos processados em sequência registrarem o que encontraram.
final class ProcessingNotes: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []

    func add(_ message: String) {
        lock.lock(); defer { lock.unlock() }
        if !messages.contains(message) { messages.append(message) }
    }

    var first: String? {
        lock.lock(); defer { lock.unlock() }
        return messages.first
    }
}

final class TextProcessor: Sendable {
    /// Guardrails de transformação em vez dos padrão. O app revisa texto que a
    /// pessoa já tem em mãos — peças criminais inclusive — e não gera conteúdo
    /// novo. Com os guardrails padrão, um trecho sobre crime sexual é recusado
    /// com "May contain unsafe content", o que inviabiliza o uso jurídico.
    private static let onDeviceModel = SystemLanguageModel(
        guardrails: .permissiveContentTransformations
    )

    /// Português do Brasil mede ~3,56 caracteres por token neste modelo.
    /// Uso 3,2 para subestimar e errar sempre para o lado seguro.
    private static let charactersPerToken = TextProcessingBudget.charactersPerToken

    /// Teto medido, e não deduzido da janela de contexto: numa única resposta o
    /// modelo local não escreve mais que ~2.400 caracteres. Acima disso ele
    /// condensa o texto em vez de transformá-lo por inteiro. Medido em pt-BR —
    /// entradas de 2.506 caracteres voltam completas (razão 1,00) e de 3.067 já
    /// voltam com 78%, com a saída travando em torno de 2.382 caracteres.
    /// A janela de 8.192 tokens comporta muito mais, mas quem manda é a saída.
    private static let outputCeilingCharacters = 2_400

    private static let minimumChunkCharacters = TextProcessingBudget.minimumChunkCharacters

    // MARK: - Disponibilidade

    static func availabilityMessage() -> String? {
        switch onDeviceModel.availability {
        case .available:
            break
        case .unavailable(let reason):
            return message(for: reason)
        }

        guard onDeviceModel.supportsLocale(Locale(identifier: "pt_BR")) else {
            return "Este modelo da Apple Intelligence não tem suporte a português do Brasil nesta versão do macOS."
        }
        return nil
    }

    /// Manda o sistema carregar o modelo enquanto o app ainda está capturando a
    /// seleção. Economiza cerca de meio segundo no primeiro uso depois de ligar
    /// o Mac; nas vezes seguintes o modelo já está na memória.
    func prewarm() {
        guard case .available = Self.onDeviceModel.availability else { return }
        let session = LanguageModelSession(model: Self.onDeviceModel)
        session.prewarm()
    }

    // MARK: - Processamento

    /// `customInstruction` vem do campo livre do painel flutuante. Quando é
    /// `nil`, vale a instrução gravada nas Preferências.
    func stream(
        _ text: String,
        action: CorrectionAction,
        customInstruction: String? = nil
    ) -> AsyncThrowingStream<ProcessingUpdate, Error> {
        AsyncThrowingStream { continuation in
            let work = Task {
                do {
                    try await self.run(
                        text,
                        action: action,
                        customInstruction: customInstruction
                    ) { update in
                        continuation.yield(update)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in work.cancel() }
        }
    }

    /// O resultado final, sem as etapas intermediárias. Usado pela Siri e pelo
    /// app Atalhos, que não exibem o texto enquanto ele é gerado.
    func process(
        _ text: String,
        action: CorrectionAction,
        customInstruction: String? = nil
    ) async throws -> String {
        var result = text
        for try await update in stream(text, action: action, customInstruction: customInstruction) {
            if case .finished(let finished) = update { result = finished }
        }
        try Task.checkCancellation()
        return result
    }

    private func run(
        _ text: String,
        action: CorrectionAction,
        customInstruction: String?,
        emit: @Sendable (ProcessingUpdate) -> Void
    ) async throws {
        if let unavailable = Self.availabilityMessage() {
            throw ProcessingError.unavailable(unavailable)
        }

        let envelope = TextEnvelope(text)
        guard !envelope.content.isEmpty else {
            emit(.finished(text))
            return
        }

        let instructions = PromptSet(
            action: action,
            customInstruction: customInstruction ?? AppPreferences.customPrompt
        )
        let notes = ProcessingNotes()
        try await Self.$notes.withValue(notes) {
            try await runChunks(envelope: envelope, action: action, instructions: instructions, emit: emit)
        }
    }

    @TaskLocal private static var notes: ProcessingNotes?

    private func runChunks(
        envelope: TextEnvelope,
        action: CorrectionAction,
        instructions: PromptSet,
        emit: @Sendable (ProcessingUpdate) -> Void
    ) async throws {
        func finish(_ text: String) {
            if let warning = Self.notes?.first { emit(.warning(warning)) }
            emit(.finished(text))
        }
        let plan = await Self.plan(
            for: envelope.content,
            action: action,
            instructions: instructions
        )
        let chunks = TextChunker.split(
            envelope.content,
            maxCharacters: plan.maxCharactersPerChunk
        )

        // Resumo, pontos, lista e tabela produzem uma estrutura única. Fatiar e
        // concatenar geraria várias listas soltas, então aqui o texto é
        // processado por partes e depois consolidado numa só.
        if chunks.count > 1, action.reformatsWholeText {
            let condensed = try await condense(
                chunks,
                action: action,
                instructions: instructions,
                plan: plan,
                envelope: envelope,
                emit: emit
            )
            finish(envelope.wrapping(condensed))
            return
        }

        var completed: [String] = []
        for chunk in chunks {
            try Task.checkCancellation()
            let result = try await process(
                chunk.text,
                action: action,
                instructions: instructions,
                plan: plan
            ) { partial in
                emit(.partial(envelope.wrapping(
                    Self.join(completed: completed, current: partial, chunks: chunks)
                )))
            }
            completed.append(result)
        }

        finish(envelope.wrapping(
            TextChunker.reassemble(processedTexts: completed, using: chunks)
        ))
    }

    /// Duas etapas: processa cada bloco e depois consolida os resultados
    /// parciais, se eles couberem numa passada só.
    private func condense(
        _ chunks: [TextChunk],
        action: CorrectionAction,
        instructions: PromptSet,
        plan: Plan,
        envelope: TextEnvelope,
        emit: @Sendable (ProcessingUpdate) -> Void
    ) async throws -> String {
        var partials: [String] = []
        for chunk in chunks {
            try Task.checkCancellation()
            let result = try await process(
                chunk.text,
                action: action,
                instructions: instructions,
                plan: plan
            ) { partial in
                emit(.partial(envelope.wrapping(
                    (partials + [partial]).joined(separator: "\n\n")
                )))
            }
            partials.append(result)
        }

        let combined = partials.joined(separator: "\n\n")
        guard combined.count <= plan.maxCharactersPerChunk else { return combined }

        try Task.checkCancellation()
        do {
            return try await process(
                combined,
                action: action,
                instructions: instructions,
                plan: plan
            ) { partial in
                emit(.partial(envelope.wrapping(partial)))
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return combined
        }
    }

    /// Envia um bloco ao modelo em streaming. Cria sessão nova por bloco para
    /// não acumular contexto entre textos diferentes. Divide e refaz o bloco em
    /// dois casos: se a janela de contexto estourar, e se o modelo devolver
    /// menos texto do que recebeu numa ação que deveria preservar o conteúdo.
    private func process(
        _ chunk: String,
        action: CorrectionAction,
        instructions: PromptSet,
        plan: Plan,
        onPartial: (String) -> Void
    ) async throws -> String {
        let result: String
        do {
            result = try await respond(
                to: chunk,
                action: action,
                instructions: instructions,
                plan: plan,
                onPartial: onPartial
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard Self.isContextOverflow(error),
                  let retried = try await splitAndRetry(
                      chunk,
                      action: action,
                      instructions: instructions,
                      plan: plan,
                      onPartial: onPartial
                  ) else {
                throw ProcessingError.generationFailed(Self.message(for: error))
            }
            return retried
        }

        guard TextOutputValidation.lostContent(output: result, input: chunk, action: action) else {
            return try await ensureFidelity(
                result,
                chunk: chunk,
                action: action,
                instructions: instructions,
                plan: plan,
                onPartial: onPartial
            )
        }
        if let retried = try await splitAndRetry(
            chunk,
            action: action,
            instructions: instructions,
            plan: plan,
            onPartial: onPartial
        ) {
            return retried
        }
        return try TextOutputValidation.validated(result, input: chunk, action: action)
    }

    /// Se o resultado virou outro texto, tenta mais uma vez, sem variação e com
    /// a tarefa reforçada. Fica com a tentativa mais fiel e, se nenhuma passar
    /// na conferência, registra o aviso para a prévia — a pessoa decide.
    private func ensureFidelity(
        _ result: String,
        chunk: String,
        action: CorrectionAction,
        instructions: PromptSet,
        plan: Plan,
        onPartial: (String) -> Void
    ) async throws -> String {
        guard case .drifted(let reason) = TextFidelity.check(output: result, input: chunk, action: action) else {
            return result
        }

        let retried: String
        do {
            retried = try await respond(
                to: chunk,
                action: action,
                instructions: instructions,
                plan: plan,
                strict: true,
                onPartial: onPartial
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Self.notes?.add(reason)
            onPartial(result)
            return result
        }

        let retriedVerdict = TextFidelity.check(output: retried, input: chunk, action: action)
        let retriedComplete = !TextOutputValidation.lostContent(output: retried, input: chunk, action: action)
        if retriedVerdict.isFaithful, retriedComplete {
            return retried
        }

        let best = retriedComplete
            && TextFidelity.score(output: retried, input: chunk) >= TextFidelity.score(output: result, input: chunk)
            ? retried : result
        if case .drifted(let finalReason) = TextFidelity.check(output: best, input: chunk, action: action) {
            Self.notes?.add(finalReason)
        }
        onPartial(best)
        return best
    }

    /// Divide o bloco ao meio e processa cada metade. Devolve `nil` quando não
    /// há como dividir mais, para o chamador decidir o que fazer.
    private func splitAndRetry(
        _ chunk: String,
        action: CorrectionAction,
        instructions: PromptSet,
        plan: Plan,
        onPartial: (String) -> Void
    ) async throws -> String? {
        guard chunk.count > Self.minimumChunkCharacters else { return nil }

        let halves = TextChunker.split(
            chunk,
            maxCharacters: max(Self.minimumChunkCharacters, chunk.count / 2)
        )
        guard halves.count > 1 else { return nil }

        var results: [String] = []
        for half in halves {
            try Task.checkCancellation()
            let result = try await process(
                half.text,
                action: action,
                instructions: instructions,
                plan: plan
            ) { partial in
                onPartial(Self.join(completed: results, current: partial, chunks: halves))
            }
            results.append(result)
        }
        return TextChunker.reassemble(processedTexts: results, using: halves)
    }

    private func respond(
        to chunk: String,
        action: CorrectionAction,
        instructions: PromptSet,
        plan: Plan,
        strict: Bool = false,
        onPartial: (String) -> Void
    ) async throws -> String {
        let session = Self.makeSession(instructions: instructions.system, plan: plan)

        // A tarefa vai na própria mensagem, antes do texto delimitado. Só nas
        // instruções de sistema ela não bastava: o modelo local respondia ao
        // conteúdo ("Escreva um poema…" voltava como um poema).
        let promptInput = instructions.message(for: chunk, strict: strict)

        var content = ""
        for try await partial in session.streamResponse(
            to: promptInput,
            options: Self.options(for: action, chunk: chunk, plan: plan, strict: strict)
        ) {
            try Task.checkCancellation()
            content = ResponseSanitizer.clean(partial.content, original: chunk)
            onPartial(content)
        }

        guard !content.isEmpty else { throw ProcessingError.emptyResponse }
        return content
    }

    private static func makeSession(
        instructions: String,
        plan: Plan
    ) -> LanguageModelSession {
        // O Private Cloud Compute não aceita configuração de guardrails, então
        // ele fica restrito aos textos longos que o modelo local não comporta,
        // e só quando a pessoa liga a opção explicitamente.
        //
        // `#available` cuida da versão em que o app roda; `#if compiler` cuida
        // da versão do SDK com que ele é compilado. Sem o segundo, o projeto
        // deixa de compilar em quem tenha só o SDK do macOS 26 — inclusive nos
        // runners da validação contínua.
        #if compiler(>=6.4)
        if plan.usesPrivateCloudCompute, #available(macOS 27.0, *) {
            let cloud = PrivateCloudComputeLanguageModel()
            if case .available = cloud.availability {
                return LanguageModelSession(model: cloud, instructions: instructions)
            }
        }
        #endif
        return LanguageModelSession(model: onDeviceModel, instructions: instructions)
    }

    private static func options(
        for action: CorrectionAction,
        chunk: String,
        plan: Plan,
        strict: Bool = false
    ) -> GenerationOptions {
        let estimatedInput = Int(Double(chunk.count) / charactersPerToken)
        let headroom = plan.contextSize - plan.instructionTokens - estimatedInput - 128
        let responseCap = max(256, headroom)

        if action.prefersDeterministicOutput || strict {
            // O rótulo do parâmetro mudou de `sampling` para `samplingMode` no
            // SDK do macOS 27. O nome antigo segue existindo lá, mas depreciado,
            // então cada SDK usa o seu.
            #if compiler(>=6.4)
            return GenerationOptions(
                samplingMode: .greedy,
                maximumResponseTokens: responseCap
            )
            #else
            return GenerationOptions(
                sampling: .greedy,
                maximumResponseTokens: responseCap
            )
            #endif
        }
        return GenerationOptions(
            temperature: action.temperature,
            maximumResponseTokens: responseCap
        )
    }

    // MARK: - Orçamento de contexto

    /// Tamanho de bloco e limites derivados da janela real do modelo, em vez de
    /// um número fixo de caracteres. A janela local tem 8.192 tokens, não os
    /// ~1.100 que o limite antigo de 4.000 caracteres supunha.
    private struct Plan: Sendable {
        let maxCharactersPerChunk: Int
        let contextSize: Int
        let instructionTokens: Int
        let usesPrivateCloudCompute: Bool
    }

    private static func plan(
        for content: String,
        action: CorrectionAction,
        instructions: PromptSet
    ) async -> Plan {
        let localContext = onDeviceModel.contextSize
        let instructionTokens = await tokenCount(
            of: instructions.system,
            fallbackCharacters: instructions.system.count
        )
        let localBudget = characters(
            context: localContext,
            instructionTokens: instructionTokens,
            action: action,
            outputCeiling: outputCeilingCharacters
        )

        let local = Plan(
            maxCharactersPerChunk: localBudget,
            contextSize: localContext,
            instructionTokens: instructionTokens,
            usesPrivateCloudCompute: false
        )

        #if compiler(>=6.4)
        if AppPreferences.usesPrivateCloudCompute,
           content.count > localBudget,
           #available(macOS 27.0, *) {
            let cloud = PrivateCloudComputeLanguageModel()
            if case .available = cloud.availability,
               let cloudContext = try? await cloud.contextSize {
                return Plan(
                    maxCharactersPerChunk: characters(
                        context: cloudContext,
                        instructionTokens: instructionTokens,
                        action: action,
                        // O modelo da nuvem é maior e não tem o mesmo teto de
                        // saída; aqui quem limita é a janela de contexto.
                        outputCeiling: .max
                    ),
                    contextSize: cloudContext,
                    instructionTokens: instructionTokens,
                    usesPrivateCloudCompute: true
                )
            }
        }
        #endif

        return local
    }

    private static func characters(
        context: Int,
        instructionTokens: Int,
        action: CorrectionAction,
        outputCeiling: Int
    ) -> Int {
        TextProcessingBudget.maximumCharacters(
            context: context,
            instructionTokens: instructionTokens,
            action: action,
            outputCeiling: outputCeiling
        )
    }

    private static func tokenCount(
        of text: String,
        fallbackCharacters: Int
    ) async -> Int {
        if #available(macOS 26.4, *) {
            if let count = try? await onDeviceModel.tokenCount(for: Instructions(text)) {
                return count
            }
        }
        return Int(Double(fallbackCharacters) / charactersPerToken)
    }

    // MARK: - Erros

    /// O macOS 27 substituiu `GenerationError` por `LanguageModelError`. Como o
    /// app tem alvo macOS 26, o compilador não avisa da troca, e capturar só o
    /// tipo antigo faz todo o tratamento de erro parar de funcionar em silêncio.
    private static func isContextOverflow(_ error: Error) -> Bool {
        #if compiler(>=6.4)
        if #available(macOS 27.0, *), let novo = error as? LanguageModelError {
            if case .contextSizeExceeded = novo { return true }
        }
        #endif
        if let antigo = error as? LanguageModelSession.GenerationError {
            if case .exceededContextWindowSize = antigo { return true }
        }
        return false
    }

    private static func message(for error: Error) -> String {
        if let processing = error as? ProcessingError {
            return processing.errorDescription ?? error.localizedDescription
        }

        #if compiler(>=6.4)
        if #available(macOS 27.0, *), let novo = error as? LanguageModelError {
            return message(for: novo)
        }
        #endif
        if let antigo = error as? LanguageModelSession.GenerationError {
            return message(for: antigo)
        }
        return error.localizedDescription
    }

    #if compiler(>=6.4)
    @available(macOS 27.0, *)
    private static func message(for error: LanguageModelError) -> String {
        switch error {
        case .contextSizeExceeded:
            return "O texto é longo demais para o modelo processar de uma vez. Selecione um trecho menor e tente novamente."
        case .guardrailViolation:
            return "O filtro de segurança da Apple Intelligence bloqueou este conteúdo. Ajuste o texto e tente novamente."
        case .refusal:
            return "O modelo recusou-se a processar este conteúdo. Ajuste o texto e tente novamente."
        case .rateLimited:
            return "Muitas solicitações em sequência. Aguarde alguns segundos e tente novamente."
        case .timeout:
            return "O modelo demorou demais para responder. Tente novamente com um trecho menor."
        case .unsupportedLanguageOrLocale:
            return "O modelo não tem suporte ao idioma deste texto."
        case .unsupportedCapability, .unsupportedGenerationGuide, .unsupportedTranscriptContent:
            return "Esta versão da Apple Intelligence não comporta esta operação."
        @unknown default:
            return error.localizedDescription
        }
    }
    #endif

    private static func message(for error: LanguageModelSession.GenerationError) -> String {
        switch error {
        case .exceededContextWindowSize:
            return "O texto é longo demais para o modelo processar de uma vez. Selecione um trecho menor e tente novamente."
        case .guardrailViolation:
            return "O filtro de segurança da Apple Intelligence bloqueou este conteúdo. Ajuste o texto e tente novamente."
        case .assetsUnavailable:
            return "Os recursos do modelo não estão disponíveis. Verifique se a Apple Intelligence terminou de ser baixada em Ajustes do Sistema."
        case .rateLimited:
            return "Muitas solicitações em sequência. Aguarde alguns segundos e tente novamente."
        default:
            return error.localizedDescription
        }
    }

    private static func message(
        for reason: SystemLanguageModel.Availability.UnavailableReason
    ) -> String {
        switch reason {
        case .deviceNotEligible:
            return "Este Mac não é compatível com a Apple Intelligence."
        case .appleIntelligenceNotEnabled:
            return "A Apple Intelligence está desativada. Ative-a em Ajustes do Sistema > Apple Intelligence e Siri."
        case .modelNotReady:
            return "O modelo da Apple Intelligence ainda está sendo preparado (download em andamento). Tente novamente em alguns minutos."
        @unknown default:
            return "A Apple Intelligence está indisponível neste momento."
        }
    }

    // MARK: - Auxiliares

    private static func join(
        completed: [String],
        current: String,
        chunks: [TextChunk]
    ) -> String {
        var result = ""
        for (index, text) in completed.enumerated() where index < chunks.count {
            result += text + chunks[index].separatorAfter
        }
        return result + current
    }
}
