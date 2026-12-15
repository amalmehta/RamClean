import Foundation
import RamCleanCore
import RamCleanTraining

// RamClean Trainer: trains the deadweight model on the answers in a RamClean data folder,
// saves it there and exits. RamClean starts it when your answers change, then loads the saved
// model, so Create ML's memory and threads go away with this process.
let args = CommandLine.arguments
guard args.count == 2 else {
    FileHandle.standardError.write(Data("Usage: RamClean Trainer <data folder>\n".utf8))
    exit(2)
}
let status = Trainer.train(DeadweightModel(directory: URL(fileURLWithPath: args[1], isDirectory: true)))
if status.isTrained {
    print(status.message)
    exit(0)
}
FileHandle.standardError.write(Data((status.message + "\n").utf8))
exit(1)
