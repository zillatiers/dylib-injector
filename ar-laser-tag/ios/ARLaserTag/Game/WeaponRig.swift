import SceneKit
import UIKit

// Procedural rifle + gloved hand, built from primitives so the project has
// zero art dependencies. Swap in a real model by dropping gun.scn into the
// bundle — the loader at the top of build() picks it up.

final class WeaponRig {
    let hipPosition = SCNVector3(0.155, -0.235, -0.40)
    let aimPosition = SCNVector3(0.0, -0.155, -0.33)

    private(set) var muzzleHolder = SCNNode()

    func build() -> SCNNode {
        if let url = Bundle.main.url(forResource: "gun", withExtension: "scn"),
           let scene = try? SCNScene(url: url, options: nil),
           let model = scene.rootNode.childNodes.first {
            let holder = SCNNode()
            holder.addChildNode(model.clone())
            muzzleHolder = SCNNode()
            muzzleHolder.position = SCNVector3(0, 0.01, -0.55)
            holder.addChildNode(muzzleHolder)
            return holder
        }

        let root = SCNNode()

        let metal = pbr(UIColor(red: 0.16, green: 0.17, blue: 0.19, alpha: 1), roughness: 0.42, metalness: 0.85)
        let polymer = pbr(UIColor(red: 0.09, green: 0.09, blue: 0.10, alpha: 1), roughness: 0.78, metalness: 0.05)
        let glove = pbr(UIColor(red: 0.10, green: 0.10, blue: 0.11, alpha: 1), roughness: 0.9, metalness: 0.02)
        let glovePad = pbr(UIColor(red: 0.22, green: 0.21, blue: 0.19, alpha: 1), roughness: 0.85, metalness: 0.02)
        let accent = pbr(UIColor(red: 0.10, green: 0.85, blue: 0.55, alpha: 1), roughness: 0.4, metalness: 0.3)

        // ---- rifle ------------------------------------------------------
        let receiver = box(0.056, 0.075, 0.34, metal)
        receiver.position = SCNVector3(0, 0, 0)
        root.addChildNode(receiver)

        let handguard = box(0.048, 0.055, 0.24, polymer)
        handguard.position = SCNVector3(0, 0.004, -0.27)
        root.addChildNode(handguard)

        let barrel = cylinder(radius: 0.011, height: 0.22, material: metal)
        barrel.eulerAngles = SCNVector3(Float.pi / 2, 0, 0)
        barrel.position = SCNVector3(0, 0.014, -0.46)
        root.addChildNode(barrel)

        let brake = cylinder(radius: 0.017, height: 0.055, material: metal)
        brake.eulerAngles = SCNVector3(Float.pi / 2, 0, 0)
        brake.position = SCNVector3(0, 0.014, -0.58)
        root.addChildNode(brake)

        let stock = box(0.05, 0.068, 0.14, polymer)
        stock.position = SCNVector3(0, -0.004, 0.22)
        root.addChildNode(stock)

        let butt = box(0.052, 0.085, 0.025, polymer)
        butt.position = SCNVector3(0, -0.012, 0.30)
        root.addChildNode(butt)

        let grip = box(0.036, 0.11, 0.052, polymer)
        grip.eulerAngles = SCNVector3(-0.32, 0, 0)
        grip.position = SCNVector3(0, -0.095, 0.075)
        root.addChildNode(grip)

        let magazine = box(0.034, 0.13, 0.072, metal)
        magazine.eulerAngles = SCNVector3(0.14, 0, 0)
        magazine.position = SCNVector3(0, -0.115, -0.055)
        root.addChildNode(magazine)

        let rail = box(0.03, 0.014, 0.30, metal)
        rail.position = SCNVector3(0, 0.046, -0.08)
        root.addChildNode(rail)

        let rearSight = box(0.034, 0.024, 0.02, metal)
        rearSight.position = SCNVector3(0, 0.062, 0.06)
        root.addChildNode(rearSight)

        let frontSight = box(0.012, 0.03, 0.012, metal)
        frontSight.position = SCNVector3(0, 0.062, -0.38)
        root.addChildNode(frontSight)

        let charge = box(0.01, 0.018, 0.06, accent)
        charge.position = SCNVector3(0.034, 0.01, 0.02)
        root.addChildNode(charge)

        // ---- gloved hand ------------------------------------------------
        let palm = box(0.078, 0.062, 0.10, glove)
        palm.eulerAngles = SCNVector3(-0.3, 0, 0)
        palm.position = SCNVector3(0.005, -0.088, 0.088)
        root.addChildNode(palm)

        // four fingers wrapping the grip
        for i in 0..<4 {
            let finger = capsule(radius: 0.0125, height: 0.062, material: glove)
            finger.eulerAngles = SCNVector3(Float.pi / 2, 0, 0)
            finger.position = SCNVector3(-0.028 + Float(i) * 0.0195, -0.083, 0.045)
            root.addChildNode(finger)

            let knuckle = box(0.017, 0.02, 0.03, glovePad)
            knuckle.position = SCNVector3(-0.028 + Float(i) * 0.0195, -0.056, 0.045)
            knuckle.eulerAngles = SCNVector3(-0.3, 0, 0)
            root.addChildNode(knuckle)
        }

        let thumb = capsule(radius: 0.0135, height: 0.075, material: glove)
        thumb.eulerAngles = SCNVector3(Float.pi / 2, 0, 0)
        thumb.position = SCNVector3(0.045, -0.072, 0.06)
        root.addChildNode(thumb)

        let wrist = capsule(radius: 0.032, height: 0.16, material: glove)
        wrist.eulerAngles = SCNVector3(1.15, 0, 0.15)
        wrist.position = SCNVector3(0.02, -0.15, 0.19)
        root.addChildNode(wrist)

        let sleeve = box(0.075, 0.075, 0.14, polymer)
        sleeve.eulerAngles = SCNVector3(1.15, 0, 0.15)
        sleeve.position = SCNVector3(0.035, -0.19, 0.27)
        root.addChildNode(sleeve)

        // ---- muzzle -----------------------------------------------------
        muzzleHolder = SCNNode()
        muzzleHolder.position = SCNVector3(0, 0.014, -0.615)
        root.addChildNode(muzzleHolder)

        return root
    }

    func makeMuzzleFlash() -> SCNNode {
        let node = SCNNode()
        let sphere = SCNSphere(radius: 0.03)
        let mat = SCNMaterial()
        mat.lightingModel = .constant
        mat.diffuse.contents = UIColor(red: 1.0, green: 0.78, blue: 0.32, alpha: 1)
        mat.emission.contents = UIColor(red: 1.0, green: 0.55, blue: 0.12, alpha: 1)
        sphere.materials = [mat]
        node.geometry = sphere
        node.opacity = 0
        node.scale = SCNVector3(1, 1, 1.6)

        let light = SCNLight()
        light.type = .omni
        light.color = UIColor(red: 1.0, green: 0.7, blue: 0.3, alpha: 1)
        light.intensity = 450
        light.attenuationEndDistance = 4
        let lightNode = SCNNode()
        lightNode.light = light
        node.addChildNode(lightNode)

        return node
    }

    // MARK: - primitives

    private func pbr(_ color: UIColor, roughness: CGFloat, metalness: CGFloat) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .physicallyBased
        m.diffuse.contents = color
        // SceneKit reads scalar material inputs through NSNumber; a raw Swift
        // CGFloat can box as an opaque value and silently take the default.
        m.roughness.contents = NSNumber(value: Double(roughness))
        m.metalness.contents = NSNumber(value: Double(metalness))
        return m
    }

    private func box(_ w: CGFloat, _ h: CGFloat, _ l: CGFloat, _ material: SCNMaterial) -> SCNNode {
        let geometry = SCNBox(width: w, height: h, length: l, chamferRadius: 0.004)
        geometry.materials = [material]
        return SCNNode(geometry: geometry)
    }

    private func cylinder(radius: CGFloat, height: CGFloat, material: SCNMaterial) -> SCNNode {
        let geometry = SCNCylinder(radius: radius, height: height)
        geometry.radialSegmentCount = 20
        geometry.materials = [material]
        return SCNNode(geometry: geometry)
    }

    private func capsule(radius: CGFloat, height: CGFloat, material: SCNMaterial) -> SCNNode {
        let geometry = SCNCapsule(capRadius: radius, height: height)
        geometry.materials = [material]
        return SCNNode(geometry: geometry)
    }
}
