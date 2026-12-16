// Copyright Whisper Notes 2026, Apache-2.0. Private screening runner.
// Every model consumes live PCM. The handle pool contains no decoded tokens.
import CoreML
import Foundation
struct Trial:Decodable {
    let hints:Int
    let handles:Int
    let alternate:[Int]
    let style:Int
    let graph:String
    let backend:String
    let decoder:String
    struct Setup:Decodable {
        let configs:[String:Trial]
        let variants:[String:[Int]]
    }
    func configure(_ config:MLModelConfiguration) {
        var opt=config.optimizationHints
        if hints&1 != 0 {opt.specializationStrategy = .fastPrediction}
        if hints&2 != 0 {opt.reshapeFrequency = .frequent}
        if hints&4 != 0 {opt.reshapeFrequency = .infrequent}
        config.optimizationHints=opt
    }
    func encoder(_ path:URL)throws->MLModel {
        let c=MLModelConfiguration()
        c.computeUnits = .cpuAndNeuralEngine
        configure(c)
        return try MLModel(contentsOf:path,configuration:c)
    }
    var units: MLComputeUnits {
        switch backend {
        case "cpu":return .cpuOnly
        case "all":return .all
        case "gpu":return .cpuAndGPU
        default:return .cpuAndNeuralEngine
        }
    }
}
final class Forward {
    let v:Vocabulary,fe:Frontend,r:Recognizer
    let model:URL,encoderURL:URL,graphs:URL,plan:Trial,shapes:[String:[Int]],lookup:WNLookup?
    var resident:[Int:MLModel]=[:],stepModels:[String:MLModel]=[:]
    var age:[Int]=[]
    init(_ tag:String,root:URL,loadTiming:Bool = true)throws {
        let inputs=root.appendingPathComponent("compare/twin/search/inputs")
        let setup=try JSONDecoder().decode(Trial.Setup.self,from:Data(contentsOf:inputs.appendingPathComponent("design.json")))
        guard let spec=setup.configs[tag]else{throw ExampleError("bad screen config")}
        plan=spec
        shapes=setup.variants
        let dir=root.appendingPathComponent("data/model")
        model=dir
        let weights=spec.alternate.isEmpty ? dir:inputs
        let enc=weights.appendingPathComponent("CohereEncoder.mlmodelc")
        encoderURL=enc
        graphs=inputs.appendingPathComponent("Frontier.mlmodelc")
        v=try Vocabulary(directory:dir, loadTiming: loadTiming)
        fe=try Frontend(directory:dir)
        let boundaryURL: URL? = loadTiming ? weights.appendingPathComponent("NanoBoundary.mlmodelc") : nil
        r=try Recognizer(directory:dir,encoderURL:enc,projectionURL:dir.appendingPathComponent("NanoCrossKV.mlmodelc"),decoderURL:dir.appendingPathComponent("NanoDecoderStep.mlmodelc"),boundaryURL:boundaryURL,trial:spec,frontier:graphs)
        lookup=spec.graph=="origin" && spec.style<0 ? nil:try WNLookup(root:dir)
        try prewarmDecoders()
    }
    /// Preloads all decoder graph variants during warm-up so medium/long utterances
    /// never stall waiting for a lazy Core ML function load after the user finishes speaking.
    func prewarmDecoders() throws {
        let variants: [String]
        switch plan.graph {
        case "resid":
            variants = ["crossSmall", "crossMedium", "crossLarge"]
        case "mixed":
            variants = ["tiny", "compact", "crossLarge"]
        default:
            variants = []
        }
        for name in variants {
            _ = try step(name)
        }
    }
    func select(_ slots:Int)throws->MLModel{
        // Reuse the single warm encoder handle for interactive dictation so changing utterance
        // lengths never triggers a surprise mid-dictation Core ML model load or extra RAM spike.
        return r.encoder
    }
    func step(_ name:String)throws->MLModel{
        if name==plan.decoder || name=="origin" {return r.step}
        if let m=stepModels[name] {return m}
        let config=MLModelConfiguration()
        config.computeUnits=plan.units
        config.functionName=name
        let m=try MLModel(contentsOf:graphs,configuration:config)
        stepModels[name]=m
        return m
    }
    func decoderName(_ valid:Int)->String{
        switch plan.graph{
        case "resid":return valid<=64 ? "crossSmall":(valid<=192 ? "crossMedium":"crossLarge")
        case "mixed":return valid<=64 ? "tiny":(valid<=192 ? "compact":"crossLarge")
        case "linear":return valid<=64 ? "tiny":(valid<=192 ? "compact":"cut")
        case "switch":return valid<=64 ? "tiny":(valid<=192 ? "compact":"main")
        case "minimize":return valid<=64 ? "tiny":(valid<=192 ? "compact":"rounded")
        case "byCross":return valid<=64 ? "short":(valid<=192 ? "narrow":"fresh")
        case "byBoth":return valid<=64 ? "tiny":(valid<=192 ? "compact":"fresh")
        case "byState":return valid<=192 ? "allMid":"allFull"
        case "byCompact":return valid<=192 ? "compact":"cut"
        default:return plan.graph
        }
    }
    func decode(_ mel:[Float],_ w:Window,_ prompt:[Int],_ encoder:MLModel,_ stage:inout [String:Double], includeTiming: Bool = true)throws->(Recognition,TimingInput?){
        guard let table=lookup else{return try r.decode(mel,window:w,prompt:prompt,chosen:encoder,includeTiming:includeTiming)}
        let t=stamp()
        let (ctx,hidden)=try autoreleasepool{try r.encode(mel,w,chosen:encoder,includeTiming:includeTiming)}
        let u=stamp()
        let pp=try zeros([6],.int32)
        for i in prompt.indices{pp[i]=NSNumber(value:prompt[i])}
        var pref=ctx;pref["prompt"]=pp
        let prefix=try predict(r.prefill,pref)
        let v=stamp()
        let name=decoderName(w.validEncoder)
        if name=="main" && plan.graph=="switch"{
            // Explicit reference implementation for larger inputs.
            let state=try DecoderCache(),tok=try zeros([1],.int32),pos=try zeros([1],.int32)
            let first=try state.consume(prefix,at:0)
            firstClock=stamp()
            var inputs=ctx
            inputs["self_keys"]=state.keys;inputs["self_values"]=state.values
            inputs["token"]=tok;inputs["position"]=pos
            let receipt=try Recognition.greedy(first:first){token,position in
                try Task.checkCancellation()
                tok[0]=NSNumber(value:token);pos[0]=NSNumber(value:position)
                return try autoreleasepool{
                    try state.consume(predict(r.step,inputs),at:position)
                }
            }
            return(receipt,hidden)
        }
        guard let def=shapes[name=="origin" ? "main":name]else{throw ExampleError("missing geometry")}
        let geom=Geometry(name,def),model=try step(name)
        let advance:(Int,Int)throws->Int
        let first:Int
        if name.hasPrefix("all") || name.hasPrefix("cross") {
            let cache=try Persist(model,geom,table:table,cross:ctx,valid:w.validEncoder)
            first=try cache.accept(prefix,0)
            advance=cache.advance
        }else {
            let cache=try StepWindow(model,geom,table:table,cross:ctx,valid:w.validEncoder,style:plan.style)
            first=try cache.accept(prefix,0)
            advance=cache.advance
        }
        firstClock=stamp()
        let start=firstClock
        var next=first,ids=[Int]()
        for position in 6...351 {
            if next==3 {break}
            if position==geom.context{
                // Never shorten the transcription to fit a specialized function.
                // Charge the full stock recomputation and explicitly record it.
                stage["overflow"]=1
                let c=MLModelConfiguration()
                c.computeUnits = .cpuAndNeuralEngine
                c.functionName="main"
                let original=try MLModel(contentsOf:self.model.appendingPathComponent("NanoDecoderStep.mlmodelc"),configuration:c)
                let fallback=try r.decode(mel,window:w,prompt:prompt,chosen:encoder,stock:original,includeTiming:includeTiming)
                firstClock=start
                return fallback
            }
            try Task.checkCancellation()
            ids.append(next)
            next=try autoreleasepool {try advance(next,position)}
        }
        if next != 3 {ids.append(next)}
        stage["encoderCross"]=u-t;stage["prefill"]=v-u;stage["setup"]=start-v;stage["decoder"]=stamp()-start
        return (Recognition(ids:ids,truncated:next != 3),hidden)
    }
    func run(_ samples:[Float],_ lang:String,_ timestamps:Bool, style:String = "verbatim")throws->Hypothesis {
        var parts=[String:Double]()
        let start=stamp()
        let prompt=try v.prompt(lang, style: style)
        let w=try Window(samples:samples.count,lengths:plan.alternate)
        let mel=try fe.features(samples,window:w)
        let f=stamp(),choice=try select(w.slots)
        let g=stamp()
        let (answer,hidden)=try decode(mel,w,prompt,choice,&parts,includeTiming:timestamps)
        let text=try v.transcript(answer.ids)
        let at=stamp()
        let tm: Timing?
        if timestamps, let hidden, let timer = r.timer, let timingVocab = v.timing {
            tm = timer.align(hidden, words: timingVocab.targets(text, language: lang))
        } else {
            tm = nil
        }
        let end=stamp()
        parts["align"]=end-at;parts["mel"]=f-start;parts["select"]=g-f
        parts["toFirst"]=firstClock-g;parts["fromFirst"]=at-firstClock
        return Hypothesis(end:end,text:text.text,tokens:answer.ids.count,bucket:"\(w.slots)",words:tm?.words.map{($0.text,$0.start,$0.end)} ?? [],note:tm?.warning ?? "",cap:answer.truncated,protocolPhase:tm?.status.rawValue ?? "off",ids:answer.ids,probabilities:[],stages:parts,ctc:tm?.words.map{[$0.ctc_start,$0.ctc_end]} ?? [])
    }
}
