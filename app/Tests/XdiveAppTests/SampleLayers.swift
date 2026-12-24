@testable import XdiveApp

/// Four made-up layers of three people, for pictures.
extension SpaceLayersController {
    static func previewSample(offline: Bool = false) -> SpaceLayersController {
        let ctrl = SpaceLayersController()
        ctrl.isOffline = offline
        if offline {
            ctrl.layers = []
            return ctrl
        }
        ctrl.layers = orderHierarchically([
            SpaceLayerRow(
                id: "layer:me",
                title: "My canvas",
                actorID: "actor:alex",
                actorName: "Alex",
                actorKind: "actor",
                provider: nil,
                parentLayerID: nil,
                depth: 0,
                visible: true,
                itemCount: 4,
                order: 0
            ),
            SpaceLayerRow(
                id: "layer:review-callouts",
                title: "Design review notes",
                actorID: "actor:alex",
                actorName: "Alex",
                actorKind: "actor",
                provider: nil,
                parentLayerID: "layer:me",
                depth: 1,
                visible: true,
                itemCount: 2,
                order: 1
            ),
            SpaceLayerRow(
                id: "layer:ada",
                title: "Ada · Research",
                actorID: "actor:ada",
                actorName: "Ada",
                actorKind: "actor",
                provider: "anthropic",
                parentLayerID: nil,
                depth: 0,
                visible: true,
                itemCount: 5,
                order: 2
            ),
            SpaceLayerRow(
                id: "layer:theo",
                title: "Theo · Layout check",
                actorID: "actor:theo",
                actorName: "Theo",
                actorKind: "actor",
                provider: "openai",
                parentLayerID: "layer:ada",
                depth: 1,
                visible: false,
                itemCount: 1,
                order: 3
            ),
        ])
        ctrl.activeLayerID = "layer:me"
        ctrl.soloLayerID = nil
        return ctrl
    }
}
