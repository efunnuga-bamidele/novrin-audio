import NovrinUI

extension Emblem {
    /// Three tracks of sound with the line that runs over them.
    static let tracks = Emblem(light: 0xB9F5E6, middle: 0x1F8A86, dark: 0x0C3148, body: square, marks: [
        .init("M58 88v16M74 72v48M90 82v28M106 66v60M122 84v24M138 76v40M154 88v16M170 80v32", stroke: 9),
        .init("M58 152v8M74 142v28M90 148v16M122 138v36M138 146v20M154 150v12", stroke: 9, opacity: 0.65),
        .init("M106 48v144", stroke: 5, opacity: 0.9),
    ])
}
extension Palette { static let sea = Palette(main: 0x1F8A86, deep: 0x125066, dark: 0x061C2A, bright: 0x9CF2DE) }
