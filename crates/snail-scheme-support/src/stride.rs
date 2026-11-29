//! Centroidal walking in a free Rapier rigid body. A planted sole can exert a
//! friction-limited contact wrench. In flight the body receives gravity alone.
//! Limbs are massless in this model. The articulated sagittal rig is in biped.
use rapier3d_f64::prelude::*;
use std::cell::RefCell;

const SIDE: usize = 25;
const DT: f64 = 1.0 / 120.0;
const MASS: f64 = 54.0;
type Field = [f64; SIDE * SIDE];

fn surface(field: &Field, x: f64, z: f64) -> (f64, f64, f64) {
    let x = (x + 12.0).clamp(0.0, 23.999999);
    let z = (z + 12.0).clamp(0.0, 23.999999);
    let i = x as usize + SIDE * z as usize;
    let (a, b) = (x.fract(), z.fract());
    let h = field[i];
    if a + b <= 1.0 {
        let (gx, gz) = (field[i + 1] - h, field[i + SIDE] - h);
        (h + a * gx + b * gz, gx, gz)
    } else {
        let k = field[i + SIDE + 1];
        let (gx, gz) = (k - field[i + SIDE], k - field[i + 1]);
        (k - (1.0 - a) * gx - (1.0 - b) * gz, gx, gz)
    }
}

fn height(field: &Field, x: f64, z: f64) -> f64 {
    surface(field, x, z).0
}

#[derive(Clone, Copy)]
struct Foot {
    position: Vector,
    liftoff: Vector,
    planted: bool,
}

impl Foot {
    fn new(x: f64, ground: &Field) -> Self {
        let position = Vector::new(x, height(ground, x, 0.0), 0.0);
        Self {
            position,
            liftoff: position,
            planted: true,
        }
    }

    fn place(&mut self, swing: f64, target: Vector, lift: f64, field: &Field) {
        if swing < 0.0 {
            if !self.planted {
                self.position = target;
            }
            self.planted = true;
        } else {
            if self.planted {
                self.liftoff = self.position;
            }
            self.planted = false;
            let u = swing.clamp(0.0, 1.0);
            self.position = self.liftoff.lerp(target, u * u * (3.0 - 2.0 * u));
        }
        self.position.y = height(field, self.position.x, self.position.z)
            + if self.planted { 0.0 } else { lift.max(0.0) };
    }
}

// Shape ratios describe a game character. Effective mass uses a segment-volume
// approximation. Uniform scale s gives mass proportional to s³ and inertia to s⁵.
#[derive(Clone, Copy)]
struct Proportions {
    leg: f64,
    torso: f64,
    breadth: f64,
    arms: f64,
}

impl Proportions {
    const STANDARD: Self = Self {
        leg: 1.0,
        torso: 1.0,
        breadth: 1.0,
        arms: 1.0,
    };

    fn mass(self) -> f64 {
        MASS * (0.32 * self.leg + 0.53 * self.torso + 0.15 * self.arms) * self.breadth.powi(2)
    }

    fn inertia(self) -> Vector {
        let vertical =
            0.45 * self.leg.powi(2) + 0.45 * self.torso.powi(2) + 0.10 * self.arms.powi(2);
        let side = self.breadth.powi(2);
        let pitch = 6.05 * vertical + 1.05 * side;
        Vector::new(pitch, 2.1 * side, pitch) * (self.mass() / MASS)
    }
}

struct Walker {
    world: PhysicsWorld,
    pelvis: RigidBodyHandle,
    feet: [Foot; 2],
    friction: f64,
    field: Field,
    proportions: Proportions,
}

fn terrain_mesh(field: &Field) -> SharedShape {
    let vertices = (0..SIDE * SIDE)
        .map(|i| Vector::new((i % SIDE) as f64 - 12.0, field[i], (i / SIDE) as f64 - 12.0))
        .collect();
    let mut triangles = Vec::new();
    for row in 0..SIDE - 1 {
        for col in 0..SIDE - 1 {
            let i = (row * SIDE + col) as u32;
            let j = i + SIDE as u32;
            triangles.extend([[i, j, i + 1], [i + 1, j, j + 1]]);
        }
    }
    SharedShape::trimesh(vertices, triangles).unwrap()
}

impl Walker {
    fn new(
        field: Field,
        mesh: SharedShape,
        friction: f64,
        hip_height: f64,
        proportions: Proportions,
    ) -> Self {
        let mut world = PhysicsWorld::default();
        world.integration_parameters.dt = DT;
        let pelvis = world.insert_body(
            RigidBodyBuilder::dynamic()
                .additional_mass_properties(MassProperties::new(
                    Vector::ZERO,
                    proportions.mass(),
                    proportions.inertia(),
                ))
                .translation(Vector::Y * (height(&field, 0.0, 0.0) + hip_height))
                .can_sleep(false),
        );
        world.insert_collider(
            ColliderBuilder::capsule_y(0.23 * proportions.torso, 0.14 * proportions.breadth)
                .mass(0.0),
            Some(pelvis),
        );
        world.insert_collider(ColliderBuilder::new(mesh), None);
        Self {
            world,
            pelvis,
            feet: [
                Foot::new(0.10 * proportions.breadth, &field),
                Foot::new(-0.10 * proportions.breadth, &field),
            ],
            friction,
            field,
            proportions,
        }
    }

    fn can_support(&self, foot: &Foot) -> bool {
        let com = self.world.bodies[self.pelvis].center_of_mass();
        let p = foot.position;
        foot.planted
            && p.x.abs() <= 12.0
            && p.z.abs() <= 12.0
            && (p - com).length() < 1.17 * self.proportions.leg
            && com.y > p.y + 0.45 * self.proportions.leg
    }

    fn support(&self) -> Option<(Vector, Vector)> {
        let mut soles = self
            .feet
            .iter()
            .filter(|foot| self.can_support(foot))
            .map(|foot| foot.position);
        let first = soles.next()?;
        Some((first, soles.next().unwrap_or(first)))
    }

    fn step(&mut self, drive: Drive) {
        for _ in 0..4 {
            if let Some((first, last)) = self.support() {
                let body = &mut self.world.bodies[self.pelvis];
                let (share, force, ankle) =
                    support_wrench(body, first, last, drive, self.friction, self.proportions);
                // Each sole gets its own triangle normal and fraction of the
                // support load, including when the soles straddle a ledge.
                for (contact, weight) in [(first, 1.0 - share), (last, share)] {
                    if weight > 0.0 {
                        let (_, gx, gz) = surface(&self.field, contact.x, contact.z);
                        let normal = Vector::new(-gx, 1.0, -gz).normalize();
                        let applied = friction_cone(force, normal, self.friction);
                        let load_ratio = (applied.dot(normal) / force.y.max(1e-9)).clamp(0.0, 1.0);
                        body.apply_impulse_at_point(applied * (DT * weight), contact, true);
                        body.apply_torque_impulse(ankle * (DT * weight * load_ratio), true);
                    }
                }
            }
            self.world.step();
        }
    }
}

// ---- Stance forces ----

#[derive(Clone, Copy)]
struct Drive {
    acceleration: Vector,
    lean: Vector,
    heading: f64,
    balance: f64,
    damping: f64,
}

fn friction_cone(force: Vector, normal: Vector, friction: f64) -> Vector {
    let load = force.dot(normal).max(0.0);
    normal * load + (force - normal * load).clamp_length_max(friction * load)
}

fn ankle_moment(excess: Vector, face: Vector, load: f64, friction: f64, p: Proportions) -> Vector {
    let facing = Vector::new(face.x, 0.0, face.z).normalize_or(Vector::Z);
    let across = Vector::Y.cross(facing);
    across
        * excess
            .dot(across)
            .clamp(-0.155 * load * p.leg, 0.155 * load * p.leg)
        + facing
            * excess
                .dot(facing)
                .clamp(-0.075 * load * p.breadth, 0.075 * load * p.breadth)
        + Vector::Y
            * excess.y.clamp(
                -0.08 * friction * load * p.breadth,
                0.08 * friction * load * p.breadth,
            )
}

fn support_wrench(
    body: &RigidBody,
    first: Vector,
    last: Vector,
    drive: Drive,
    friction: f64,
    proportions: Proportions,
) -> (f64, Vector, Vector) {
    let com = body.center_of_mass();
    let mass = body.mass();
    let load = (mass * (9.81 + drive.acceleration.y)).clamp(0.0, mass * 26.0);
    let tangent = (mass * Vector::new(drive.acceleration.x, 0.0, drive.acceleration.z))
        .clamp_length_max(friction * load);
    let force = tangent + Vector::Y * load;
    let up = body.rotation() * Vector::Y;
    let face = body.rotation() * Vector::Z;
    let turn = drive.heading - face.x.atan2(face.z);
    let torque = drive.balance * up.cross(drive.lean.normalize_or(Vector::Y))
        + Vector::Y * (42.0 * turn.sin().atan2(turn.cos()))
        - drive.damping * body.angvel();

    // The centres of the planted soles bound the centre of pressure.
    let h = (com.y - first.y).max(0.1);
    let ideal =
        com + Vector::new(torque.z - h * force.x, 0.0, -torque.x - h * force.z) / load.max(1.0);
    let span = last - first;
    let t = ((ideal - first).dot(span) / span.length_squared().max(1e-8)).clamp(0.0, 1.0);
    let contact = first + span * t;
    let excess = torque - (contact - com).cross(force);
    let ankle = ankle_moment(excess, face, load, friction, proportions);

    // At the edge of the sole, arresting rotation costs horizontal speed.
    let residual = excess - ankle;
    let change = Vector::new(residual.z / h, 0.0, -residual.x / h);
    let supported = Vector::Y * load + (tangent + change).clamp_length_max(friction * load);
    (t, supported, ankle)
}

// ---- Scalar boundary ----

thread_local! {
    static FIELDS: RefCell<Vec<(Field, Option<SharedShape>)>> = const { RefCell::new(Vec::new()) };
    static WALK: RefCell<Option<Walker>> = const { RefCell::new(None) };
}

#[unsafe(export_name = "snail:stride/sample")]
pub extern "C" fn sample(slot: i64, index: i64, value: f64) {
    FIELDS.with_borrow_mut(|fields| {
        let slot = slot as usize;
        if fields.len() <= slot {
            fields.resize(slot + 1, ([0.0; SIDE * SIDE], None));
        }
        fields[slot].0[index as usize] = value;
        fields[slot].1 = None;
    });
}

#[unsafe(export_name = "snail:stride/reset")]
pub extern "C" fn reset(slot: i64, friction: f64, h: f64) {
    install_walker(slot, friction, h, Proportions::STANDARD);
}

#[unsafe(export_name = "snail:stride/reset-shaped")]
pub extern "C" fn reset_shaped(
    slot: i64,
    friction: f64,
    h: f64,
    leg: f64,
    torso: f64,
    breadth: f64,
    arms: f64,
) {
    assert!(
        [leg, torso, breadth, arms]
            .into_iter()
            .all(|s| s.is_finite() && s > 0.0),
        "expected positive finite body proportions"
    );
    install_walker(
        slot,
        friction,
        h,
        Proportions {
            leg,
            torso,
            breadth,
            arms,
        },
    );
}

fn install_walker(slot: i64, friction: f64, h: f64, p: Proportions) {
    let (field, mesh) = FIELDS.with_borrow_mut(|fields| {
        let (field, mesh) = &mut fields[slot as usize];
        let shape = mesh.get_or_insert_with(|| terrain_mesh(field));
        (*field, shape.clone())
    });
    WALK.set(Some(Walker::new(field, mesh, friction, h, p)));
}

#[unsafe(export_name = "snail:stride/foot")]
pub extern "C" fn foot(side: i64, swing: f64, x: f64, z: f64, clearance: f64) {
    WALK.with_borrow_mut(|state| {
        let w = state.as_mut().unwrap();
        w.feet[side as usize].place(swing, Vector::new(x, 0.0, z), clearance, &w.field);
    });
}

#[unsafe(export_name = "snail:stride/drive")]
pub extern "C" fn drive(ax: f64, ay: f64, az: f64, lx: f64, lz: f64, yaw: f64, kp: f64, kd: f64) {
    WALK.with_borrow_mut(|s| {
        s.as_mut().unwrap().step(Drive {
            acceleration: Vector::new(ax, ay, az),
            lean: Vector::new(lx, 1.0, lz),
            heading: yaw,
            balance: kp,
            damping: kd,
        })
    });
}

#[unsafe(export_name = "snail:stride/push")]
pub extern "C" fn push(x: f64, y: f64, z: f64) {
    WALK.with_borrow_mut(|s| {
        let w = s.as_mut().unwrap();
        let body = &mut w.world.bodies[w.pelvis];
        // Rapier normally installs the collider's mass properties on the
        // first substep. A shoulder impulse is also valid immediately at reset.
        if body.mass() == 0.0 {
            body.recompute_mass_properties_from_colliders(&w.world.colliders);
        }
        let shoulder =
            body.center_of_mass() + body.rotation() * Vector::Y * (0.38 * w.proportions.torso);
        body.apply_impulse_at_point(Vector::new(x, y, z), shoulder, true);
    });
}

#[unsafe(export_name = "snail:stride/height")]
pub extern "C" fn terrain_height(x: f64, z: f64) -> f64 {
    WALK.with_borrow(|s| height(&s.as_ref().unwrap().field, x, z))
}

#[unsafe(export_name = "snail:stride/state")]
pub extern "C" fn state(index: i64) -> f64 {
    WALK.with_borrow(|s| {
        let w = s.as_ref().unwrap();
        let b = &w.world.bodies[w.pelvis];
        let p = b.translation();
        match index {
            0..=2 => p[index as usize],
            3..=5 => b.linvel()[(index - 3) as usize],
            6..=8 => (b.rotation() * Vector::Y)[(index - 6) as usize],
            9 => {
                let f = b.rotation() * Vector::Z;
                f.x.atan2(f.z)
            }
            10 => height(&w.field, p.x, p.z),
            11..=16 => w.feet[((index - 11) / 3) as usize].position[((index - 11) % 3) as usize],
            17..=18 => {
                if w.feet[(index - 17) as usize].planted {
                    1.0
                } else {
                    0.0
                }
            }
            19 => w.proportions.leg,
            20..=21 => f64::from(w.can_support(&w.feet[(index - 20) as usize])),
            _ => unreachable!("unknown spatial walking observation"),
        }
    })
}

// ---- Tests ----

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_command_has_no_horizontal_authority_without_support() {
        let field = [0.0; SIDE * SIDE];
        let mut walker = Walker::new(field, terrain_mesh(&field), 0.8, 2.0, Proportions::STANDARD);
        walker.step(Drive {
            acceleration: Vector::new(12.0, 10.0, 8.0),
            lean: Vector::Y,
            heading: 1.3,
            balance: 170.0,
            damping: 16.0,
        });
        let v = walker.world.bodies[walker.pelvis].linvel();
        assert!(v.x.abs() + v.z.abs() < 1e-10 && v.y < -0.3);
    }

    #[test]
    fn a_planted_sole_stays_fixed_until_swing() {
        let field = [0.0; SIDE * SIDE];
        let mut foot = Foot::new(0.1, &field);
        let start = foot.position;
        let target = Vector::new(0.2, 0.0, 0.5);
        foot.place(-1.0, target, 0.1, &field);
        assert_eq!(foot.position, start);
        foot.place(0.5, target, 0.12, &field);
        assert!(foot.position.z > start.z && foot.position.y == 0.12);
        foot.place(-1.0, target, 0.0, &field);
        assert_eq!(foot.position, target);
    }

    #[test]
    fn uniformly_scaled_bodies_obey_volume_and_inertia_scaling() {
        let s = 1.14_f64;
        let shaped = Proportions {
            leg: s,
            torso: s,
            breadth: s,
            arms: s,
        };
        assert!((shaped.mass() - MASS * s.powi(3)).abs() < 1e-10);
        assert!((shaped.inertia() - Proportions::STANDARD.inertia() * s.powi(5)).length() < 1e-10);
    }

    #[test]
    fn a_shove_changes_velocity_by_impulse_over_the_shaped_mass() {
        sample(0, 0, 0.0);
        for (breadth, arms) in [(0.85, 0.95), (1.15, 1.05)] {
            let p = Proportions {
                breadth,
                arms,
                ..Proportions::STANDARD
            };
            reset_shaped(0, 0.8, 0.85, p.leg, p.torso, p.breadth, p.arms);
            push(15.0, 0.0, 0.0);
            assert!((state(3) - 15.0 / p.mass()).abs() < 1e-10);
            assert!((state(11) - 0.10 * breadth).abs() < 1e-10);
            assert_eq!(state(19), 1.0);
            WALK.with_borrow(|slot| {
                let w = slot.as_ref().unwrap();
                let spin = w.world.bodies[w.pelvis].angvel().z;
                assert!((spin + 15.0 * 0.38 / p.inertia().z).abs() < 1e-10);
            });
        }
    }

    #[test]
    fn leg_reach_and_sole_moments_use_the_same_shape_as_the_body() {
        let field = [0.0; SIDE * SIDE];
        let p = Proportions {
            leg: 0.8,
            breadth: 1.2,
            ..Proportions::STANDARD
        };
        let short = Walker::new(field, terrain_mesh(&field), 0.8, 1.0, p);
        let regular = Walker::new(field, terrain_mesh(&field), 0.8, 1.0, Proportions::STANDARD);
        assert!(short.support().is_none() && regular.support().is_some());
        let moment = ankle_moment(Vector::splat(1e5), Vector::Z, 100.0, 0.8, p);
        assert!((moment.x - 15.5 * p.leg).abs() < 1e-10);
        assert!((moment.z - 7.5 * p.breadth).abs() < 1e-10);
    }

    #[test]
    fn friction_tracks_the_contact_triangle_at_a_drop() {
        let mut field = [0.0; SIDE * SIDE];
        field[13 * SIDE + 13] = -1.5;
        let (level, gx, gz) = surface(&field, 0.25, 0.25);
        assert_eq!((level, gx, gz), (0.0, 0.0, 0.0));
        let (slope, gx, gz) = surface(&field, 0.75, 0.75);
        assert_eq!((slope, gx, gz), (-0.75, -1.5, -1.5));
        let normal = Vector::new(-gx, 1.0, -gz).normalize();
        let force = friction_cone(Vector::new(200.0, 50.0, 0.0), normal, 0.4);
        let load = force.dot(normal);
        assert!((force - normal * load).length() <= 0.4 * load + 1e-9);
        assert_eq!(friction_cone(-normal, normal, 0.4), Vector::ZERO);
    }
}
